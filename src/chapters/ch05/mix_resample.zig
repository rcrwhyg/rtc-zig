//! Mix two tones, resample, and write WAVs.
//!
//! Provenance: toc-topic (5.3.1 mixing/equalization and 5.3.2 resampling) +
//! project-original. This is not a reproduction of book prose or a specific
//! algorithm from the book.
//!
//! This combines the audio building blocks: generate 440 Hz and 660 Hz, add
//! them with per-input gain, low-pass-free downsample by linear interpolation,
//! and write both stages. The table makes three things visible:
//!
//!   * peak and RMS add differently: two uncorrelated tones sum in power;
//!   * a gain above 1 can push the sum past full scale, which the encoder
//!     clamps and the statistics count as clipped samples;
//!   * resampling preserves duration while the frame count changes.
//!
//!   rtc-zig run ch05/03_mix_resample
//!   rtc-zig run ch05/03_mix_resample -- --gain-a 1.5 --gain-b 1.5 --amplitude 0.8
//!   rtc-zig run ch05/03_mix_resample -- --dst-rate 8000 --freq-b 3000

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const audio = @import("../../audio/format.zig");
const tone = @import("../../audio/tone.zig");
const mixer = @import("../../audio/mixer.zig");
const resample = @import("../../audio/resample.zig");
const wav = @import("../../audio/wav.zig");

const Analysis = struct {
    peak: f64,
    rms: f64,
    clipped: usize,
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const seconds = try args.u32Value(argv, "--seconds", 1);
    const sample_rate = try args.u32Value(argv, "--rate", 48_000);
    const dst_rate = try args.u32Value(argv, "--dst-rate", 16_000);
    const channels = try args.u32Value(argv, "--channels", 2);
    const freq_a = try args.u32Value(argv, "--freq-a", 440);
    const freq_b = try args.u32Value(argv, "--freq-b", 660);
    const prefix = args.value(argv, "--out") orelse "mix";

    const amplitude = try floatArg(ctx, argv, "--amplitude", 0.5) orelse return;
    const gain_a = try floatArg(ctx, argv, "--gain-a", 1.0) orelse return;
    const gain_b = try floatArg(ctx, argv, "--gain-b", 1.0) orelse return;

    const sample_format: audio.SampleFormat = if (args.value(argv, "--format")) |name| blk: {
        if (std.mem.eql(u8, name, "s16")) break :blk .s16;
        if (std.mem.eql(u8, name, "f32")) break :blk .f32;
        try ctx.stdout.print("unknown sample format '{s}', expected s16 or f32\n", .{name});
        return;
    } else .s16;

    if (seconds == 0 or dst_rate == 0) {
        try ctx.stdout.writeAll("--seconds and --dst-rate must be greater than zero\n");
        return;
    }
    if (channels == 0 or channels > std.math.maxInt(u16)) {
        try ctx.stdout.print("--channels must be in 1..{d}\n", .{std.math.maxInt(u16)});
        return;
    }

    const audio_format: audio.AudioFormat = .{
        .sample_rate = sample_rate,
        .channels = @intCast(channels),
        .sample_format = sample_format,
    };
    const frames = audio_format.framesForMilliseconds(seconds * 1000);

    const tone_a = tone.generate(ctx.gpa, audio_format, frames, @floatFromInt(freq_a), amplitude) catch |err| {
        try ctx.stdout.print("cannot generate tone A: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(tone_a);

    const tone_b = tone.generate(ctx.gpa, audio_format, frames, @floatFromInt(freq_b), amplitude) catch |err| {
        try ctx.stdout.print("cannot generate tone B: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(tone_b);

    const mixed = mixer.mix(ctx.gpa, tone_a, tone_b, audio_format, gain_a, gain_b) catch |err| {
        try ctx.stdout.print("cannot mix: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(mixed.pcm);

    const downsampled = resample.resampleLinear(ctx.gpa, mixed.pcm, audio_format, dst_rate) catch |err| {
        try ctx.stdout.print("cannot resample: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(downsampled);

    const mixed_analysis = analyze(mixed.pcm, audio_format);
    const down_analysis = analyze(downsampled, audio_format);
    const dst_format: audio.AudioFormat = .{
        .sample_rate = dst_rate,
        .channels = audio_format.channels,
        .sample_format = audio_format.sample_format,
    };

    try ctx.stdout.print(
        "config   : {d} Hz -> {d} Hz, {d} ch, {s}, {d} s\n",
        .{ sample_rate, dst_rate, channels, @tagName(sample_format), seconds },
    );
    try ctx.stdout.print(
        "tones    : {d} Hz and {d} Hz, amplitude {d:.2}, gains {d:.2}/{d:.2}\n\n",
        .{ freq_a, freq_b, amplitude, gain_a, gain_b },
    );
    if (freq_b > dst_rate / 2 or freq_a > dst_rate / 2) {
        try ctx.stdout.print(
            "warning  : a tone is above Nyquist ({d} Hz); the resampled file will alias\n",
            .{dst_rate / 2},
        );
    }

    try ctx.stdout.writeAll("stage       frames    peak     rms  clipped    bytes\n");
    try printRow(ctx, "tone A", tone_a, audio_format, analyze(tone_a, audio_format));
    try printRow(ctx, "tone B", tone_b, audio_format, analyze(tone_b, audio_format));
    try printRow(ctx, "mix", mixed.pcm, audio_format, .{
        .peak = mixed.peak,
        .rms = mixed_analysis.rms,
        .clipped = mixed.clipped,
    });
    try printRow(ctx, "resampled", downsampled, dst_format, down_analysis);

    const mixed_path = try std.fmt.allocPrint(ctx.gpa, "{s}_48k.wav", .{prefix});
    defer ctx.gpa.free(mixed_path);
    const down_path = try std.fmt.allocPrint(ctx.gpa, "{s}_16k.wav", .{prefix});
    defer ctx.gpa.free(down_path);

    try writeWav(ctx, mixed_path, audio_format, mixed.pcm);
    try writeWav(ctx, down_path, dst_format, downsampled);

    try ctx.stdout.print("\nwrote    : {s}\n", .{mixed_path});
    try ctx.stdout.print("wrote    : {s}\n", .{down_path});

    if (mixed.clipped > 0) {
        try ctx.stdout.print(
            "note     : {d} samples exceeded full scale and were clamped; lower the gains or amplitude\n",
            .{mixed.clipped},
        );
    } else {
        try ctx.stdout.writeAll("note     : no clipping; try --gain-a 1.5 --gain-b 1.5 --amplitude 0.8\n");
    }
}

fn floatArg(ctx: Context, argv: []const []const u8, name: []const u8, default: f64) !?f64 {
    const text = args.value(argv, name) orelse return default;
    const value = std.fmt.parseFloat(f64, text) catch {
        try ctx.stdout.print("{s} expects a number, got '{s}'\n", .{ name, text });
        return null;
    };
    return value;
}

fn analyze(pcm: []const u8, audio_format: audio.AudioFormat) Analysis {
    const sample_bytes = audio_format.sample_format.bytes();
    var peak: f64 = 0.0;
    var sum: f64 = 0.0;
    var clipped: usize = 0;
    var count: usize = 0;

    var offset: usize = 0;
    while (offset + sample_bytes <= pcm.len) : (offset += sample_bytes) {
        const value = audio_format.decodeSample(pcm[offset..][0..sample_bytes]);
        const magnitude = @abs(value);
        peak = @max(peak, magnitude);
        if (magnitude > 1.0) clipped += 1;
        sum += value * value;
        count += 1;
    }

    return .{
        .peak = peak,
        .rms = if (count == 0) 0.0 else @sqrt(sum / @as(f64, @floatFromInt(count))),
        .clipped = clipped,
    };
}

fn printRow(ctx: Context, label: []const u8, pcm: []const u8, audio_format: audio.AudioFormat, stats: Analysis) !void {
    const frames = audio_format.framesForBytes(pcm.len) catch 0;
    try ctx.stdout.print(
        "{s:<11} {d:>6} {d:>7.3} {d:>7.3} {d:>7} {d:>8}\n",
        .{ label, frames, stats.peak, stats.rms, stats.clipped, pcm.len },
    );
}

fn writeWav(ctx: Context, path: []const u8, audio_format: audio.AudioFormat, pcm: []const u8) !void {
    const encoded = wav.encodePcm(ctx.gpa, audio_format, pcm) catch |err| {
        try ctx.stdout.print("cannot encode {s}: {s}\n", .{ path, @errorName(err) });
        return;
    };
    defer ctx.gpa.free(encoded);
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = encoded }) catch |err| {
        try ctx.stdout.print("cannot write {s}: {s}\n", .{ path, @errorName(err) });
    };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Mix two sine waves, resample linearly, and write both stages as WAV.
        \\
        \\Usage:
        \\  rtc-zig run ch05/03_mix_resample [options]
        \\
        \\Options:
        \\  --seconds <n>     Duration (default 1)
        \\  --rate <hz>       Source rate (default 48000)
        \\  --dst-rate <hz>   Destination rate (default 16000)
        \\  --channels <n>    Channel count (default 2)
        \\  --freq-a <hz>     First tone (default 440)
        \\  --freq-b <hz>     Second tone (default 660)
        \\  --amplitude <v>   Peak of each tone, 0..1 (default 0.5)
        \\  --gain-a <v>      Gain of tone A (default 1.0)
        \\  --gain-b <v>      Gain of tone B (default 1.0)
        \\  --format s16|f32  Sample format (default s16)
        \\  --out <prefix>    Output prefix (default mix -> mix_48k.wav, mix_16k.wav)
        \\
    );
}
