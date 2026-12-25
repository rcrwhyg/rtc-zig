//! AGC and VAD on a synthetic signal.
//!
//! Provenance: toc-topic (4.4.2 AGC and 4.4.4 VAD) + project-original
//! teaching models.
//!
//! The signal repeats four 0.5 s segments: very quiet, loud, silence, medium.
//! The VAD sees the original block; the AGC then scales it in place. Printing
//! every 100 ms makes the two behaviours visible:
//!
//!   * AGC gain rises during quiet input and falls during loud input;
//!   * VAD is active for loud/medium, inactive for quiet and silence, with a
//!     short hangover after each active block.
//!
//!   rtc-zig run ch04/04_agc_vad
//!   rtc-zig run ch04/04_agc_vad -- --seconds 4 --target 0.1 --attack 0.5

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const audio = @import("../../audio/format.zig");
const preprocessing = @import("../../audio/preprocess.zig");
const wav = @import("../../audio/wav.zig");

const quiet_amplitude = 0.01;
const loud_amplitude = 0.5;
const medium_amplitude = 0.05;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const seconds = try args.u32Value(argv, "--seconds", 2);
    const sample_rate = try args.u32Value(argv, "--rate", 48_000);
    const channels = try args.u32Value(argv, "--channels", 2);
    const block_ms = try args.u32Value(argv, "--block-ms", 10);
    const frequency = try args.u32Value(argv, "--freq", 440);
    const print_every = try args.u32Value(argv, "--print-every", 10);
    const out_path = args.value(argv, "--out") orelse "agc.wav";

    const target = try floatArg(ctx, argv, "--target", 0.1) orelse return;
    const attack = try floatArg(ctx, argv, "--attack", 0.3) orelse return;
    const release = try floatArg(ctx, argv, "--release", 0.1) orelse return;
    const threshold = try floatArg(ctx, argv, "--threshold", 0.01) orelse return;

    if (seconds == 0 or block_ms == 0 or channels == 0 or channels > std.math.maxInt(u16)) {
        try ctx.stdout.writeAll("seconds/block-ms/channels must be positive\n");
        return;
    }
    if (print_every == 0) {
        try ctx.stdout.writeAll("--print-every must be greater than zero\n");
        return;
    }
    if (target <= 0.0 or threshold < 0.0) {
        try ctx.stdout.writeAll("--target must be > 0 and --threshold >= 0\n");
        return;
    }

    const audio_format: audio.AudioFormat = .{
        .sample_rate = sample_rate,
        .channels = @intCast(channels),
        .sample_format = .s16,
    };
    const frames = audio_format.framesForMilliseconds(seconds * 1000);
    const pcm = try buildSignal(ctx.gpa, audio_format, frames, @floatFromInt(frequency));
    defer ctx.gpa.free(pcm);

    const block_frames = @max(audio_format.framesForMilliseconds(block_ms), 1);
    const block_bytes = audio_format.bytesForFrames(block_frames);

    var agc = preprocessing.Agc.init(.{
        .target_rms = target,
        .attack = attack,
        .release = release,
    });
    var vad = preprocessing.Vad.init(.{
        .energy_threshold = threshold,
        .hangover_blocks = 2,
    });

    try ctx.stdout.print(
        "format  : {d} Hz, {d} ch, block {d} ms ({d} frames)\n",
        .{ sample_rate, channels, block_ms, block_frames },
    );
    try ctx.stdout.print(
        "agc     : target {d:.3}, attack {d:.2}, release {d:.2}\nvad     : threshold {d:.4}\n\n",
        .{ target, attack, release, threshold },
    );
    try ctx.stdout.writeAll("time   rms_in   gain  rms_out  vad  hold\n");

    var gain_min: f64 = std.math.inf(f64);
    var gain_max: f64 = 0.0;
    var clipped: usize = 0;
    var active_blocks: usize = 0;
    var total_blocks: usize = 0;
    var transitions: usize = 0;
    var previous_speech = false;

    var start: usize = 0;
    while (start < pcm.len) : (start += block_bytes) {
        const length = @min(block_bytes, pcm.len - start);
        const block = pcm[start..][0..length];

        const vad_result = vad.process(block, audio_format);
        const agc_result = agc.processInPlace(block, audio_format);

        total_blocks += 1;
        gain_min = @min(gain_min, agc_result.gain);
        gain_max = @max(gain_max, agc_result.gain);
        clipped += agc_result.clipped;
        if (vad_result.speech) active_blocks += 1;
        if (vad_result.speech != previous_speech) transitions += 1;
        previous_speech = vad_result.speech;

        if (total_blocks == 1 or total_blocks % print_every == 0) {
            const time_ms = start / audio_format.bytesPerFrame() * 1000 / @as(usize, audio_format.sample_rate);
            try ctx.stdout.print(
                "{d:>5}.{d:0>3}  {d:>6.3}  {d:>5.2}  {d:>7.3}   {s:<3} {d}\n",
                .{
                    time_ms / 1000,
                    time_ms % 1000,
                    agc_result.rms_in,
                    agc_result.gain,
                    agc_result.rms_out,
                    if (vad_result.speech) "on" else "off",
                    vad_result.hangover,
                },
            );
        }
    }

    try ctx.stdout.print(
        "\nagc gain: min {d:.2}, max {d:.2}, final {d:.2}, clipped {d}\n",
        .{ gain_min, gain_max, agc.gain, clipped },
    );
    try ctx.stdout.print(
        "vad     : {d}/{d} blocks active ({d:.0}%), {d} transitions\n",
        .{
            active_blocks,
            total_blocks,
            if (total_blocks == 0) 0.0 else 100.0 * @as(f64, @floatFromInt(active_blocks)) / @as(f64, @floatFromInt(total_blocks)),
            transitions,
        },
    );

    const encoded = wav.encodePcm(ctx.gpa, audio_format, pcm) catch |err| {
        try ctx.stdout.print("cannot encode WAV: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(encoded);
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out_path, .data = encoded }) catch |err| {
        try ctx.stdout.print("cannot write '{s}': {s}\n", .{ out_path, @errorName(err) });
        return;
    };
    try ctx.stdout.print("wrote   : {s}\n", .{out_path});
}

fn buildSignal(
    gpa: std.mem.Allocator,
    audio_format: audio.AudioFormat,
    frames: usize,
    frequency: f64,
) ![]u8 {
    const stride = audio_format.bytesPerFrame();
    const sample_bytes = audio_format.sample_format.bytes();
    const channels: usize = audio_format.channels;
    const rate: f64 = @floatFromInt(audio_format.sample_rate);
    const step = 2.0 * std.math.pi * frequency / rate;

    const pcm = try gpa.alloc(u8, frames * stride);
    errdefer gpa.free(pcm);

    var frame: usize = 0;
    while (frame < frames) : (frame += 1) {
        const seconds = @as(f64, @floatFromInt(frame)) / rate;
        const amplitude = segmentAmplitude(seconds);
        const value = @sin(step * @as(f64, @floatFromInt(frame))) * amplitude;
        var channel: usize = 0;
        while (channel < channels) : (channel += 1) {
            const offset = frame * stride + channel * sample_bytes;
            audio_format.encodeSample(value, pcm[offset..][0..sample_bytes]);
        }
    }
    return pcm;
}

fn segmentAmplitude(seconds: f64) f64 {
    const phase = @mod(seconds, 2.0);
    if (phase < 0.5) return quiet_amplitude;
    if (phase < 1.0) return loud_amplitude;
    if (phase < 1.5) return 0.0;
    return medium_amplitude;
}

fn floatArg(ctx: Context, argv: []const []const u8, name: []const u8, default: f64) !?f64 {
    const text = args.value(argv, name) orelse return default;
    const value = std.fmt.parseFloat(f64, text) catch {
        try ctx.stdout.print("{s} expects a number, got '{s}'\n", .{ name, text });
        return null;
    };
    return value;
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run AGC and VAD over quiet/loud/silence/medium segments.
        \\
        \\Usage:
        \\  rtc-zig run ch04/04_agc_vad [options]
        \\
        \\Options:
        \\  --seconds <n>      Duration (default 2; the pattern repeats every 2 s)
        \\  --rate <hz>        Sample rate (default 48000)
        \\  --channels <n>     Channel count (default 2)
        \\  --block-ms <n>     Processing block (default 10)
        \\  --freq <hz>        Tone frequency (default 440)
        \\  --target <v>       AGC target RMS (default 0.1)
        \\  --attack <v>       AGC downward coefficient (default 0.3)
        \\  --release <v>      AGC upward coefficient (default 0.1)
        \\  --threshold <v>    VAD energy threshold (default 0.01)
        \\  --print-every <n>  Print every n blocks (default 10)
        \\  --out <path>       Processed WAV (default agc.wav)
        \\
    );
}
