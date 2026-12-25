//! AEC + ANS on a synthetic far-end/near-end signal.
//!
//! Provenance: toc-topic (4.4.1 AEC and 4.4.3 ANS) + project-original. NLMS
//! and spectral subtraction are project-selected teaching algorithms; this
//! lesson does not claim that the book prescribes them.
//!
//! The lesson builds a known echo path, feeds it a broadband far-end signal,
//! and runs two stages:
//!
//!   1. `audio/aec.zig`: NLMS adaptive filter with double-talk freeze;
//!   2. `audio/ans.zig`: 512-point spectral-subtraction noise suppressor.
//!
//! The first 0.5 s are noise-only, which gives the ANS its calibration frames.
//! The far-end starts after that; a near-end tone starts at `--near-end-at` so
//! double talk and near-end preservation can be observed. The last 0.5 s are
//! noise-only again, which makes the ANS attenuation measurable.
//!
//!   rtc-zig run ch04/05_aec_ans
//!   rtc-zig run ch04/05_aec_ans -- --seconds 6 --echo-delay 120
//!   rtc-zig run ch04/05_aec_ans -- --taps 512 --near-end-amp 0.3

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const aec_mod = @import("../../audio/aec.zig");
const ans_mod = @import("../../audio/ans.zig");
const wav = @import("../../audio/wav.zig");
const format = @import("../../audio/format.zig");

const ans_frame = 512;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const seconds = try args.u32Value(argv, "--seconds", 5);
    const sample_rate = try args.u32Value(argv, "--rate", 48_000);
    const calibrate_ms = try args.u32Value(argv, "--calibrate-ms", 500);
    const tail_ms = try args.u32Value(argv, "--tail-ms", 500);
    const taps = try args.u32Value(argv, "--taps", 256);
    const echo_delay = try args.u32Value(argv, "--echo-delay", 80);
    const reflection_delay = try args.u32Value(argv, "--reflection-delay", 37);
    const near_end_at = try args.u32Value(argv, "--near-end-at", 3);
    const near_len_ms = try args.u32Value(argv, "--near-len-ms", 1000);
    const near_freq = try args.u32Value(argv, "--near-freq", 440);
    const print_every_ms = try args.u32Value(argv, "--print-every-ms", 500);
    const out_dir = args.value(argv, "--out-dir") orelse ".";

    const step = try floatArg(ctx, argv, "--step", 0.5) orelse return;
    const echo_gain = try floatArg(ctx, argv, "--echo-gain", 0.6) orelse return;
    const reflection_gain = try floatArg(ctx, argv, "--reflection-gain", -0.25) orelse return;
    const far_amp = try floatArg(ctx, argv, "--far-amp", 0.3) orelse return;
    const near_amp = try floatArg(ctx, argv, "--near-amp", 0.2) orelse return;
    const noise_amp = try floatArg(ctx, argv, "--noise", 0.02) orelse return;
    const seed = try args.u64Value(argv, "--seed", 0x5eed_1234);

    if (seconds == 0 or sample_rate < 8_000 or taps == 0) {
        try ctx.stdout.writeAll("--seconds, --rate (>= 8000) and --taps must be positive\n");
        return;
    }
    if (echo_delay == 0 or echo_delay + reflection_delay >= taps) {
        try ctx.stdout.writeAll("--echo-delay + --reflection-delay must be smaller than --taps\n");
        return;
    }
    if (calibrate_ms == 0 or tail_ms == 0 or calibrate_ms + tail_ms >= seconds * 1000) {
        try ctx.stdout.writeAll("--calibrate-ms and --tail-ms must leave room for the signal\n");
        return;
    }
    if (step <= 0.0 or step >= 2.0) {
        try ctx.stdout.writeAll("--step must be in (0, 2)\n");
        return;
    }
    if (print_every_ms == 0) {
        try ctx.stdout.writeAll("--print-every-ms must be greater than zero\n");
        return;
    }

    const rate: usize = @intCast(sample_rate);
    const total: usize = @as(usize, @intCast(seconds)) * rate;
    const calibration_samples: usize = @as(usize, @intCast(calibrate_ms)) * rate / 1000;
    const tail_samples: usize = @as(usize, @intCast(tail_ms)) * rate / 1000;
    const near_start: usize = @min(@as(usize, @intCast(near_end_at)) * rate, total);
    const near_end: usize = @min(near_start + @as(usize, @intCast(near_len_ms)) * rate / 1000, total);
    const far_until: usize = total - tail_samples;

    if (near_start < calibration_samples and near_start < total) {
        try ctx.stdout.writeAll("--near-end-at must be after --calibrate-ms\n");
        return;
    }
    if (near_start < total and near_end > far_until) {
        try ctx.stdout.writeAll("--near-end must finish before the noise tail\n");
        return;
    }
    if (far_until <= calibration_samples + rate / 2) {
        try ctx.stdout.writeAll("the far-end segment is too short to measure ERLE\n");
        return;
    }
    if (far_amp < 0.0 or far_amp > 1.0 or near_amp < 0.0 or near_amp > 1.0 or
        noise_amp < 0.0 or noise_amp > 1.0)
    {
        try ctx.stdout.writeAll("--far-amp, --near-amp and --noise must be in 0..1\n");
        return;
    }

    const far = try ctx.gpa.alloc(f32, total);
    defer ctx.gpa.free(far);
    const mic = try ctx.gpa.alloc(f32, total);
    defer ctx.gpa.free(mic);
    const aec_out = try ctx.gpa.alloc(f32, total);
    defer ctx.gpa.free(aec_out);
    const ans_out = try ctx.gpa.alloc(f32, total);
    defer ctx.gpa.free(ans_out);

    var aec = aec_mod.Aec.init(ctx.gpa, .{
        .taps = taps,
        .step = @floatCast(step),
    }) catch |err| {
        try ctx.stdout.print("cannot create the AEC: {s}\n", .{@errorName(err)});
        return;
    };
    defer aec.deinit(ctx.gpa);

    const ans_hop = ans_frame / 2;
    const available_calibration_frames = calibration_samples / ans_hop;
    if (available_calibration_frames < 4) {
        try ctx.stdout.writeAll("--calibrate-ms is too short for the ANS frame size\n");
        return;
    }
    const calibration_frames: u32 = @intCast(available_calibration_frames - 2);

    var suppressor = ans_mod.Suppressor(ans_frame).init(.{
        .calibration_frames = calibration_frames,
        .oversubtraction = 1.5,
        .floor_gain = 0.1,
        .smoothing = 0.7,
        .noise_update_threshold = noise_amp * 1.5,
    });

    const history_len: usize = @intCast(@max(taps, echo_delay + reflection_delay + 1));
    const far_history = try ctx.gpa.alloc(f32, history_len);
    defer ctx.gpa.free(far_history);
    @memset(far_history, 0.0);

    var rng_far: u32 = @truncate(seed);
    var rng_noise: u32 = @truncate(seed ^ 0x9e37_79b9);
    var frozen_samples: usize = 0;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const far_sample: f32 = if (i >= calibration_samples and i < far_until)
            nextNoise(&rng_far) * @as(f32, @floatCast(far_amp))
        else
            0.0;
        far[i] = far_sample;
        far_history[i % history_len] = far_sample;

        const direct = far_history[(i + history_len - echo_delay) % history_len];
        const reflection = far_history[(i + history_len - echo_delay - reflection_delay) % history_len];
        const echo = @as(f32, @floatCast(echo_gain)) * direct +
            @as(f32, @floatCast(reflection_gain)) * reflection;

        var near: f32 = 0.0;
        if (i >= near_start and i < near_end) {
            const t = @as(f32, @floatFromInt(i - near_start)) /
                @as(f32, @floatFromInt(rate));
            near = @as(f32, @floatCast(near_amp)) *
                @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(near_freq)) * t);
        }

        const noise = nextNoise(&rng_noise) * @as(f32, @floatCast(noise_amp));
        const microphone = echo + near + noise;
        mic[i] = microphone;

        aec_out[i] = aec.process(microphone, far_sample);
        if (aec.frozen) frozen_samples += 1;
        ans_out[i] = suppressor.push(aec_out[i]);
    }

    try ctx.stdout.print("format   : {d} Hz mono f32\n", .{sample_rate});
    try ctx.stdout.print("echo     : {d} samples ({d:.1} ms), gain {d:.2}, reflection +{d} ({d:.1} ms), gain {d:.2}\n", .{
        echo_delay,
        @as(f64, @floatFromInt(echo_delay)) * 1000.0 / @as(f64, @floatFromInt(rate)),
        echo_gain,
        reflection_delay,
        @as(f64, @floatFromInt(reflection_delay)) * 1000.0 / @as(f64, @floatFromInt(rate)),
        reflection_gain,
    });
    try ctx.stdout.print("aec      : {d} taps, step {d:.2}\n", .{ taps, step });
    try ctx.stdout.print("ans      : {d}-point STFT, {d} calibration frames, floor {d:.2}\n", .{
        ans_frame,
        calibration_frames,
        0.1,
    });
    try ctx.stdout.print("signal   : {d} s, far-end {d}..{d} ms, near-end {d}..{d} ms\n", .{
        seconds,
        calibration_samples * 1000 / rate,
        far_until * 1000 / rate,
        near_start * 1000 / rate,
        near_end * 1000 / rate,
    });
    try ctx.stdout.writeAll("\ntime    mic_rms  aec_rms   erle   ans_rms\n");

    var last_print: usize = 0;
    const print_interval = @as(usize, @intCast(print_every_ms)) * rate / 1000;
    i = 0;
    while (i < total) : (i += 1) {
        if (i + 1 - last_print >= print_interval) {
            const start = last_print;
            const end = i + 1;
            const mic_power = meanSquare(mic[start..end]);
            const aec_power = meanSquare(aec_out[start..end]);
            const ans_power = meanSquare(ans_out[start..end]);
            const erle = if (mic_power > 1e-12 and aec_power > 1e-12)
                10.0 * std.math.log10(mic_power / aec_power)
            else
                0.0;
            try ctx.stdout.print("{d:>5.1}s  {d:>7.4}  {d:>7.4}  {d:>6.1}  {d:>7.4}\n", .{
                @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(rate)),
                @sqrt(mic_power),
                @sqrt(aec_power),
                erle,
                @sqrt(ans_power),
            });
            last_print = i + 1;
        }
    }

    // Steady echo: from 0.5 s after the far-end starts until near-end speech.
    const steady_start = calibration_samples + rate / 2;
    const steady_end = @min(near_start, far_until);
    const steady_erle = if (steady_end > steady_start)
        erleDb(mic[steady_start..steady_end], aec_out[steady_start..steady_end])
    else
        0.0;

    // ANS attenuation in the final noise-only tail, skipping the STFT latency.
    const tail_start = @min(total - tail_samples + ans_frame, total);
    const tail_noise_in = if (tail_start < total) rms(aec_out[tail_start..total]) else 0.0;
    const tail_noise_out = if (tail_start < total) rms(ans_out[tail_start..total]) else 0.0;
    const ans_reduction = if (tail_noise_in > 1e-12 and tail_noise_out > 1e-12)
        20.0 * std.math.log10(tail_noise_in / tail_noise_out)
    else
        0.0;

    const near_slice = mic[near_start..near_end];
    const near_aec_slice = aec_out[near_start..near_end];
    const near_ans_slice = ans_out[near_start..near_end];

    try ctx.stdout.print("\nsteady ERLE : {d:.1} dB (mic -> AEC, before double talk)\n", .{steady_erle});
    try ctx.stdout.print("double talk : {d} samples frozen ({d:.1}% of the run)\n", .{
        frozen_samples,
        100.0 * @as(f64, @floatFromInt(frozen_samples)) / @as(f64, @floatFromInt(total)),
    });
    try ctx.stdout.print("near-end    : mic {d:.4}, AEC {d:.4}, ANS {d:.4} RMS{s}\n", .{
        rms(near_slice),
        rms(near_aec_slice),
        rms(near_ans_slice),
        if (near_slice.len == 0) " (disabled)" else "",
    });
    try ctx.stdout.print("noise tail  : AEC {d:.5} -> ANS {d:.5} RMS ({d:.1} dB)\n", .{
        tail_noise_in,
        tail_noise_out,
        ans_reduction,
    });

    try writeWav(ctx, sample_rate, out_dir, "aec_far.wav", far);
    try writeWav(ctx, sample_rate, out_dir, "aec_mic.wav", mic);
    try writeWav(ctx, sample_rate, out_dir, "aec_out.wav", aec_out);
    try writeWav(ctx, sample_rate, out_dir, "aec_ans.wav", ans_out);
}

fn nextNoise(state: *u32) f32 {
    state.* = state.* *% 1664525 +% 1013904223;
    return @as(f32, @floatFromInt(state.* >> 8)) / 8_388_608.0 - 1.0;
}

fn meanSquare(samples: []const f32) f64 {
    var sum: f64 = 0;
    for (samples) |value| sum += @as(f64, value) * @as(f64, value);
    return if (samples.len == 0) 0 else sum / @as(f64, @floatFromInt(samples.len));
}

fn rms(samples: []const f32) f64 {
    return @sqrt(meanSquare(samples));
}

fn erleDb(mic: []const f32, residual: []const f32) f64 {
    const mic_power = meanSquare(mic);
    const residual_power = meanSquare(residual);
    if (residual_power <= 0 or mic_power <= 0) return 0.0;
    return 10.0 * std.math.log10(mic_power / residual_power);
}

fn writeWav(
    ctx: Context,
    sample_rate: u32,
    dir: []const u8,
    name: []const u8,
    samples: []const f32,
) !void {
    const audio_format: format.AudioFormat = .{
        .sample_rate = sample_rate,
        .channels = 1,
        .sample_format = .f32,
    };
    const pcm = try ctx.gpa.alloc(u8, samples.len * audio_format.sample_format.bytes());
    defer ctx.gpa.free(pcm);
    for (samples, 0..) |sample, index| {
        audio_format.encodeSample(@floatCast(sample), pcm[index * 4 ..][0..4]);
    }

    const encoded = wav.encodePcm(ctx.gpa, audio_format, pcm) catch |err| {
        try ctx.stdout.print("cannot encode {s}: {s}\n", .{ name, @errorName(err) });
        return;
    };
    defer ctx.gpa.free(encoded);

    const path = try std.fmt.allocPrint(ctx.gpa, "{s}/{s}", .{ dir, name });
    defer ctx.gpa.free(path);
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = encoded }) catch |err| {
        try ctx.stdout.print("cannot write {s}: {s}\n", .{ path, @errorName(err) });
        return;
    };
    try ctx.stdout.print("wrote    : {s}\n", .{path});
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
        \\Run AEC (NLMS) and ANS (spectral subtraction) on a synthetic signal.
        \\
        \\Usage:
        \\  rtc-zig run ch04/05_aec_ans [options]
        \\
        \\Options:
        \\  --seconds <n>          Duration (default 5)
        \\  --rate <hz>            Sample rate (default 48000)
        \\  --calibrate-ms <n>     Noise-only ANS calibration (default 500)
        \\  --tail-ms <n>          Noise-only tail for measurement (default 500)
        \\  --taps <n>             AEC filter length (default 256)
        \\  --step <v>             NLMS step in (0, 2) (default 0.5)
        \\  --echo-delay <n>       Direct echo delay in samples (default 80)
        \\  --echo-gain <v>        Direct echo gain (default 0.6)
        \\  --reflection-delay <n> Extra delay for the reflection (default 37)
        \\  --reflection-gain <v>  Reflection gain (default -0.25)
        \\  --near-end-at <s>      Near-end talker start (default 3)
        \\  --near-len-ms <n>      Near-end duration (default 1000)
        \\  --near-freq <hz>       Near-end tone (default 440)
        \\  --near-amp <v>         Near-end amplitude (default 0.2)
        \\  --far-amp <v>          Far-end noise amplitude (default 0.3)
        \\  --noise <v>            Background noise amplitude (default 0.02)
        \\  --seed <n>             Noise seed (default 0x5eed1234)
        \\  --print-every-ms <n>   Progress interval (default 500)
        \\  --out-dir <path>       Where to write the four WAV files (default .)
        \\
    );
}
