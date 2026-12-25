//! Spectral-subtraction noise suppression (ANS).
//!
//! Provenance: toc-topic (4.4.3 ANS) + project-original. Spectral subtraction
//! is a project-selected teaching method, not a claim about the book's chosen
//! algorithm. The implementation is a streaming STFT:
//!
//!   * periodic Hann analysis window, 50% overlap, overlap-add synthesis;
//!   * the first `calibration_frames` frames estimate the noise magnitude per
//!     bin (the lesson feeds noise-only audio during that period);
//!   * after calibration, each bin gets
//!     `gain = max(floor, 1 - oversubtraction * noise / magnitude)`;
//!   * the gain is smoothed over time to reduce musical noise.
//!
//! This is a teaching implementation. It has no voice-activity detector, no
//! minimum-statistics noise tracker and no perceptually motivated gain floor.
//! Those are the next steps listed in `doc/rtc/audio.md`.

const std = @import("std");
const fft = @import("fft.zig");

pub const Options = struct {
    /// Frames used to learn the noise spectrum. Feed noise-only audio here.
    calibration_frames: u32 = 30,
    /// Subtract more than the estimated noise magnitude (1.5 is common).
    oversubtraction: f64 = 1.5,
    /// Never attenuate a bin below this gain.
    floor_gain: f64 = 0.1,
    /// Gain smoothing per frame (0 = no smoothing, close to 1 = slow).
    smoothing: f64 = 0.7,
    /// Noise update rate while the frame is below the threshold.
    noise_update: f64 = 0.98,
    /// Frame RMS below which the noise estimate keeps adapting.
    noise_update_threshold: f64 = 0.02,
};

fn magnitude(value: fft.Complex) f64 {
    return @sqrt(value.re * value.re + value.im * value.im);
}

/// Creates a streaming suppressor with a compile-time frame size.
///
/// `n` must be a power of two. The output is delayed by `n` samples; the first
/// `n/2` samples of the first frame are a Hann fade-in, so callers that compare
/// input and output should discard at least `n` samples.
pub fn Suppressor(comptime n: usize) type {
    comptime {
        if (n < 8 or (n & (n - 1)) != 0) {
            @compileError("ANS frame size must be a power of two >= 8");
        }
    }

    const hop = n / 2;
    const bins = n / 2 + 1;

    return struct {
        const Self = @This();

        options: Options,
        window: [n]f64,
        input: [n]f64 = @splat(0.0),
        overlap: [n]f64 = @splat(0.0),
        noise: [bins]f64 = @splat(0.0),
        calibration_sum: [bins]f64 = @splat(0.0),
        gain: [bins]f64 = @splat(1.0),
        pending: usize = 0,
        calibration_count: u32 = 0,
        calibrated: bool = false,
        out_ring: [n]f32 = @splat(0.0),
        out_read: usize = 0,
        out_write: usize = 0,
        out_count: usize = 0,
        frames: u64 = 0,

        pub fn init(options: Options) Self {
            var self: Self = .{
                .options = options,
                .window = @splat(0.0),
            };
            for (0..n) |i| {
                const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) /
                    @as(f64, @floatFromInt(n));
                self.window[i] = 0.5 - 0.5 * @cos(phase);
            }
            // Zero calibration means "no noise model": the gains stay at 1.
            self.calibrated = options.calibration_frames == 0;
            return self;
        }

        pub fn reset(self: *Self) void {
            self.input = @splat(0.0);
            self.overlap = @splat(0.0);
            self.noise = @splat(0.0);
            self.calibration_sum = @splat(0.0);
            self.gain = @splat(1.0);
            self.pending = 0;
            self.calibration_count = 0;
            self.calibrated = self.options.calibration_frames == 0;
            self.out_ring = @splat(0.0);
            self.out_read = 0;
            self.out_write = 0;
            self.out_count = 0;
            self.frames = 0;
        }

        /// Pushes one input sample and returns one output sample.
        /// During the initial `n`-sample latency the return value is zero.
        pub fn push(self: *Self, sample: f32) f32 {
            self.input[self.pending] = sample;
            self.pending += 1;

            if (self.pending == n) {
                self.processFrame();
                std.mem.copyForwards(f64, self.input[0 .. n - hop], self.input[hop..n]);
                self.pending = hop;
            }

            if (self.out_count == 0) return 0.0;
            const value = self.out_ring[self.out_read];
            self.out_read = if (self.out_read + 1 == n) 0 else self.out_read + 1;
            self.out_count -= 1;
            return value;
        }

        /// Convenience wrapper for block processing. The shorter of the two
        /// slices is processed.
        pub fn processBlock(self: *Self, input: []const f32, output: []f32) void {
            const len = @min(input.len, output.len);
            for (0..len) |i| output[i] = self.push(input[i]);
        }

        fn processFrame(self: *Self) void {
            var spectrum: [n]fft.Complex = undefined;
            var frame_power: f64 = 0;

            for (0..n) |i| {
                const sample = self.input[i];
                frame_power += sample * sample;
                spectrum[i] = .{ .re = sample * self.window[i], .im = 0.0 };
            }
            fft.fft(n, &spectrum);

            const frame_rms = @sqrt(frame_power / @as(f64, @floatFromInt(n)));

            if (!self.calibrated) {
                for (0..bins) |k| {
                    self.calibration_sum[k] += magnitude(spectrum[k]);
                }
                self.calibration_count += 1;
                if (self.calibration_count >= self.options.calibration_frames) {
                    const count: f64 = @floatFromInt(self.calibration_count);
                    for (0..bins) |k| self.noise[k] = self.calibration_sum[k] / count;
                    self.calibrated = true;
                }
                for (0..bins) |k| self.gain[k] = 1.0;
            } else {
                if (frame_rms < self.options.noise_update_threshold) {
                    for (0..bins) |k| {
                        const mag = magnitude(spectrum[k]);
                        self.noise[k] = self.options.noise_update * self.noise[k] +
                            (1.0 - self.options.noise_update) * mag;
                    }
                }

                for (0..bins) |k| {
                    const mag = magnitude(spectrum[k]);
                    const target = @max(
                        self.options.floor_gain,
                        1.0 - self.options.oversubtraction * self.noise[k] / (mag + 1e-12),
                    );
                    self.gain[k] = self.options.smoothing * self.gain[k] +
                        (1.0 - self.options.smoothing) * target;
                }
            }

            // Apply the gain to both halves of the Hermitian spectrum.
            for (0..bins) |k| {
                spectrum[k].re *= self.gain[k];
                spectrum[k].im *= self.gain[k];
                if (k != 0 and k != n / 2) {
                    const mirror = n - k;
                    spectrum[mirror].re *= self.gain[k];
                    spectrum[mirror].im *= self.gain[k];
                }
            }

            fft.ifft(n, &spectrum);

            // Analysis window only. Periodic Hann with 50% hop satisfies the
            // COLA condition, so unity gains reconstruct the input.
            for (0..n) |i| self.overlap[i] += spectrum[i].re;
            for (0..hop) |i| {
                self.out_ring[self.out_write] = @floatCast(self.overlap[i]);
                self.out_write = if (self.out_write + 1 == n) 0 else self.out_write + 1;
                self.out_count += 1;
            }
            std.mem.copyForwards(f64, self.overlap[0 .. n - hop], self.overlap[hop..n]);
            @memset(self.overlap[n - hop .. n], 0.0);
            self.frames += 1;
        }
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn nextNoise(state: *u32) f32 {
    state.* = state.* *% 1664525 +% 1013904223;
    return @as(f32, @floatFromInt(state.* >> 8)) / 8_388_608.0 - 1.0;
}

fn rms(samples: []const f32) f64 {
    var sum: f64 = 0;
    for (samples) |value| sum += @as(f64, value) * @as(f64, value);
    return if (samples.len == 0) 0 else @sqrt(sum / @as(f64, @floatFromInt(samples.len)));
}

test "unity gains reconstruct the input after the latency" {
    const n = 64;
    const S = Suppressor(n);
    var ans = S.init(.{
        .calibration_frames = 0,
        .smoothing = 0.0,
    });

    const total = n * 8;
    var input: [total]f32 = undefined;
    var output: [total]f32 = undefined;
    for (0..total) |i| {
        const t = @as(f32, @floatFromInt(i));
        input[i] = 0.4 * @sin(0.11 * t) + 0.1 * @cos(0.31 * t);
        output[i] = ans.push(input[i]);
    }

    // The streaming stage delays by n-1 samples: the frame is processed on
    // the sample that fills it, and its first output exits on that same call.
    // The first n/2 samples of frame 0 are a fade-in.
    var i: usize = n + n / 2;
    while (i < total) : (i += 1) {
        try std.testing.expectApproxEqAbs(input[i - (n - 1)], output[i], 1e-5);
    }
}

test "suppresses stationary noise and keeps a stronger tone" {
    const n = 256;
    const S = Suppressor(n);
    var ans = S.init(.{
        .calibration_frames = 20,
        .oversubtraction = 1.5,
        .floor_gain = 0.1,
        .smoothing = 0.7,
        .noise_update_threshold = 0.0,
    });

    var rng: u32 = 0x00c0_ffee;
    const rate = 48_000;
    const calibration_samples = n * 24;
    const noise_only_samples = n * 16;
    const tone_samples = n * 8;

    // 1. Calibrate on noise-only frames.
    var i: usize = 0;
    while (i < calibration_samples) : (i += 1) {
        _ = ans.push(nextNoise(&rng) * 0.05);
    }

    // 2. More noise only: measure the attenuation after the gains settle.
    var noise_in: [noise_only_samples]f32 = undefined;
    var noise_out: [noise_only_samples]f32 = undefined;
    i = 0;
    while (i < noise_only_samples) : (i += 1) {
        const sample = nextNoise(&rng) * 0.05;
        noise_in[i] = sample;
        noise_out[i] = ans.push(sample);
    }
    const quiet_start = n * 8;
    const input_rms = rms(noise_in[quiet_start..]);
    const output_rms = rms(noise_out[quiet_start..]);
    try std.testing.expect(input_rms > 0.01);
    try std.testing.expect(output_rms < input_rms * 0.25);

    // 3. A 1 kHz tone above the noise must survive.
    var tone_in: [tone_samples]f32 = undefined;
    var tone_out: [tone_samples]f32 = undefined;
    i = 0;
    while (i < tone_samples) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / rate;
        const sample = 0.3 * @sin(2.0 * std.math.pi * 1000.0 * t) +
            nextNoise(&rng) * 0.05;
        tone_in[i] = sample;
        tone_out[i] = ans.push(sample);
    }
    const tone_start = n * 4;
    const tone_input_rms = rms(tone_in[tone_start..]);
    const tone_output_rms = rms(tone_out[tone_start..]);
    try std.testing.expect(tone_output_rms > tone_input_rms * 0.7);
}

test "reset returns to the initial latency state" {
    const S = Suppressor(32);
    var ans = S.init(.{ .calibration_frames = 0 });
    var rng: u32 = 1;
    var i: usize = 0;
    while (i < 1000) : (i += 1) _ = ans.push(nextNoise(&rng));

    ans.reset();
    try std.testing.expectEqual(@as(u64, 0), ans.frames);
    try std.testing.expectEqual(@as(f32, 0.0), ans.push(0.5));
}
