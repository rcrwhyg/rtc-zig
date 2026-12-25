//! WAV inspection and a generated PCM round trip (book ch04 / 4.1-4.2).
//!
//! Upstream has no WAV code or sample file, so the lesson can do two things:
//!
//!   rtc-zig run ch04/01_wav_info -- --file some.wav
//!   rtc-zig run ch04/01_wav_info -- --seconds 1 --freq 440 --out tone.wav
//!
//! Without `--file` it synthesizes a sine wave, encodes it as a WAV in memory,
//! parses those exact bytes back, and prints the result. That exercises the
//! writer and reader against each other instead of a hand-written fixture.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const audio = @import("../../audio/format.zig");
const wav = @import("../../audio/wav.zig");
const tone = @import("../../audio/tone.zig");

const max_bytes: usize = 256 * 1024 * 1024;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    if (args.value(argv, "--file")) |path| {
        return inspectFile(ctx, path);
    }
    return generateAndInspect(ctx);
}

fn inspectFile(ctx: Context, path: []const u8) !void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        path,
        ctx.gpa,
        .limited(max_bytes),
    ) catch |err| {
        try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };
    defer ctx.gpa.free(bytes);

    const info = wav.parse(bytes) catch |err| {
        try ctx.stdout.print("not a readable WAV: {s}\n", .{@errorName(err)});
        return;
    };

    try printHeader(ctx, "file", path, bytes.len, info);
    try printStats(ctx, info, info.data(bytes));
}

fn generateAndInspect(ctx: Context) !void {
    const argv = ctx.args;
    const seconds = try args.u32Value(argv, "--seconds", 1);
    const sample_rate = try args.u32Value(argv, "--rate", 48_000);
    const channels = try args.u32Value(argv, "--channels", 2);
    const frequency = try args.u32Value(argv, "--freq", 440);
    const amplitude = blk: {
        const text = args.value(argv, "--amplitude") orelse break :blk 0.5;
        break :blk std.fmt.parseFloat(f64, text) catch {
            try ctx.stdout.print("--amplitude expects a number, got '{s}'\n", .{text});
            return;
        };
    };
    const sample_format: audio.SampleFormat = if (args.value(argv, "--format")) |name| blk: {
        if (std.mem.eql(u8, name, "s16")) break :blk .s16;
        if (std.mem.eql(u8, name, "f32")) break :blk .f32;
        try ctx.stdout.print("unknown sample format '{s}', expected s16 or f32\n", .{name});
        return;
    } else .s16;

    if (seconds == 0) {
        try ctx.stdout.writeAll("--seconds must be greater than zero\n");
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

    const pcm = tone.generate(ctx.gpa, audio_format, frames, @floatFromInt(frequency), amplitude) catch |err| {
        try ctx.stdout.print("cannot generate the tone: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(pcm);

    const encoded = wav.encodePcm(ctx.gpa, audio_format, pcm) catch |err| {
        try ctx.stdout.print("cannot encode the WAV: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(encoded);

    if (args.value(argv, "--out")) |out_path| {
        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out_path, .data = encoded }) catch |err| {
            try ctx.stdout.print("cannot write '{s}': {s}\n", .{ out_path, @errorName(err) });
            return;
        };
    }

    // Parse the bytes we just produced: writer and reader are checked together.
    const info = wav.parse(encoded) catch |err| {
        try ctx.stdout.print("the generated WAV does not parse: {s}\n", .{@errorName(err)});
        return;
    };

    try printHeader(ctx, "generated", "sine wave", encoded.len, info);
    try printStats(ctx, info, info.data(encoded));

    if (args.value(argv, "--out")) |out_path| {
        try ctx.stdout.print("wrote   : {s}\n", .{out_path});
    } else {
        try ctx.stdout.writeAll("hint    : add --out tone.wav to write the generated file\n");
    }
}

fn printHeader(ctx: Context, kind: []const u8, label: []const u8, total_bytes: usize, info: wav.Info) !void {
    const fmt = info.format;
    try ctx.stdout.print("source  : {s} ({s}, {d} bytes)\n", .{ kind, label, total_bytes });
    try ctx.stdout.print(
        "format  : {s}, {d} Hz, {d} ch, {d} bit\n",
        .{ formatName(fmt.sample_format), fmt.sample_rate, fmt.channels, fmt.sample_format.bits() },
    );
    try ctx.stdout.print("block   : {d} bytes/frame, {d} bytes/s\n", .{
        fmt.bytesPerFrame(),
        fmt.bytesPerSecond(),
    });
    try ctx.stdout.print("data    : {d} bytes at offset {d}\n", .{ info.data_size, info.data_offset });

    const frames = info.frameCount();
    const duration = fmt.durationForFrames(frames);
    const seconds_part = @divTrunc(duration.nanoseconds, std.time.ns_per_s);
    const millis_part: u32 = @intCast(@divTrunc(@mod(duration.nanoseconds, std.time.ns_per_s), std.time.ns_per_ms));
    try ctx.stdout.print("frames  : {d} ({d}.{d:0>3} s)\n", .{
        frames,
        seconds_part,
        millis_part,
    });

    if (info.fact_samples) |samples| try ctx.stdout.print("fact    : {d} samples\n", .{samples});
    if (info.channel_mask) |mask| try ctx.stdout.print("mask    : 0x{x}\n", .{mask});
    if (info.valid_bits) |bits| try ctx.stdout.print("valid   : {d} bit\n", .{bits});
}

fn printStats(ctx: Context, info: wav.Info, data: []const u8) !void {
    const fmt = info.format;
    const frames = info.frameCount();
    const channels: usize = fmt.channels;
    const sample_bytes = fmt.sample_format.bytes();
    const stride = fmt.bytesPerFrame();

    var peaks: [8]f64 = @splat(0.0);
    var sums: [8]f64 = @splat(0.0);
    var overall_sum: f64 = 0.0;
    var overall_count: usize = 0;

    var frame: usize = 0;
    while (frame < frames) : (frame += 1) {
        var channel: usize = 0;
        while (channel < channels) : (channel += 1) {
            const offset = frame * stride + channel * sample_bytes;
            const value = fmt.decodeSample(data[offset..][0..sample_bytes]);
            overall_sum += value * value;
            overall_count += 1;
            if (channels <= peaks.len) {
                peaks[channel] = @max(peaks[channel], @abs(value));
                sums[channel] += value * value;
            }
        }
    }

    if (channels <= peaks.len) {
        var max_peak: f64 = 0.0;
        for (peaks[0..channels]) |value| max_peak = @max(max_peak, value);
        try ctx.stdout.writeAll("peak    :");
        for (0..channels) |channel| {
            try ctx.stdout.print(" {s} {d:.3}", .{ channelName(channel, channels), peaks[channel] });
        }
        try ctx.stdout.print(" ({d:.1} dBFS)\n", .{toDb(max_peak)});
        try ctx.stdout.writeAll("rms     :");
        for (0..channels) |channel| {
            const rms = @sqrt(sums[channel] / @as(f64, @floatFromInt(frames)));
            try ctx.stdout.print(" {s} {d:.3}", .{ channelName(channel, channels), rms });
        }
        try ctx.stdout.print(" ({d:.1} dBFS)\n", .{toDb(@sqrt(overall_sum / @as(f64, @floatFromInt(overall_count))))});
    } else {
        try ctx.stdout.print("rms     : {d:.3} ({d:.1} dBFS), {d} channels\n", .{
            @sqrt(overall_sum / @as(f64, @floatFromInt(overall_count))),
            toDb(@sqrt(overall_sum / @as(f64, @floatFromInt(overall_count)))),
            channels,
        });
    }

    // First few frames, so a wrong channel order or byte order is obvious.
    const shown = @min(frames, 6);
    try ctx.stdout.writeAll("first   :");
    frame = 0;
    while (frame < shown) : (frame += 1) {
        try ctx.stdout.writeAll(" |");
        var channel: usize = 0;
        while (channel < @min(channels, 2)) : (channel += 1) {
            const offset = frame * stride + channel * sample_bytes;
            const value = fmt.decodeSample(data[offset..][0..sample_bytes]);
            try ctx.stdout.print(" {s} {d:.3}", .{ channelName(channel, channels), value });
        }
    }
    try ctx.stdout.writeAll(" |\n");
}

fn formatName(sample_format: audio.SampleFormat) []const u8 {
    return switch (sample_format) {
        .u8 => "PCM U8",
        .s16 => "PCM S16LE",
        .s24 => "PCM S24LE",
        .s32 => "PCM S32LE",
        .f32 => "IEEE F32LE",
    };
}

fn channelName(channel: usize, channels: usize) []const u8 {
    if (channels == 1) return "M";
    if (channels == 2) return if (channel == 0) "L" else "R";
    return "C";
}

fn toDb(value: f64) f64 {
    if (value <= 0.0) return -std.math.inf(f64);
    return 20.0 * @log10(value);
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Inspect a WAV file, or generate a sine wave and parse it back.
        \\
        \\Usage:
        \\  rtc-zig run ch04/01_wav_info [options]
        \\
        \\Options:
        \\  --file <path>       Inspect an existing WAV
        \\  --seconds <n>       Generated duration (default 1)
        \\  --rate <hz>         Sample rate (default 48000)
        \\  --channels <n>      Channel count (default 2)
        \\  --freq <hz>         Tone frequency (default 440)
        \\  --amplitude <0..1>  Peak amplitude (default 0.5)
        \\  --format s16|f32    Sample format (default s16)
        \\  --out <path>        Write the generated WAV
        \\
    );
}
