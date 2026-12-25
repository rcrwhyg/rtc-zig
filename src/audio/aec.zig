//! Acoustic echo cancellation with a normalized LMS adaptive filter.
//!
//! Provenance: toc-topic (4.4.1 AEC) + project-original. NLMS is a
//! project-selected teaching model, not a claim about the book's algorithm.
//! The model is deliberately small and inspectable: one adaptive FIR per
//! channel, sample by sample.
//!
//!   echo[n] ~= sum_i w[i] * reference[n - i]
//!   error[n] = microphone[n] - echo[n]
//!   w[i] += step * error[n] * reference[n - i] / (||reference||^2 + eps)
//!
//! The normalization makes the step size independent of the reference level.
//! A simple double-talk detector freezes adaptation when the residual power is
//! large relative to the microphone power: after convergence the residual is
//! small, while during double talk it is roughly the near-end signal. Without
//! the freeze a near-end talker drives the filter away from the echo path.
//!
//! This is a teaching implementation: no delay estimation, no nonlinear echo
//! suppression, no sub-band processing, and no multi-channel reference. Real
//! AEC products add all of those.

const std = @import("std");

pub const Options = struct {
    /// FIR length. The echo path must fit inside this window.
    taps: usize = 256,
    /// NLMS step size. Stable for 0 < step < 2; 0.5 converges quickly.
    step: f32 = 0.5,
    /// Added to the reference power to avoid division by zero.
    regularization: f32 = 1e-6,
    /// Freeze adaptation when the residual power exceeds this fraction of the
    /// microphone power. A converged filter leaves a small residual; during
    /// double talk the residual is roughly the near-end signal.
    double_talk_error_ratio: f32 = 0.3,
    /// Only run the double-talk detector when the microphone has some power.
    /// Raise this above the background-noise floor so silence is not mistaken
    /// for double talk.
    double_talk_min_power: f32 = 2e-3,
    /// Smoothing for the two power trackers (0..1, higher = slower).
    power_smoothing: f32 = 0.999,
};

pub const Aec = struct {
    options: Options,
    weights: []f32,
    history: []f32,
    /// Index of the newest reference sample in `history`.
    pos: usize = 0,
    mic_power: f32 = 0,
    echo_power: f32 = 0,
    error_power: f32 = 0,
    samples: u64 = 0,
    /// Samples with a non-trivial reference. Double-talk detection waits for
    /// this to grow, otherwise an unconverged filter looks like double talk.
    active_samples: u64 = 0,
    /// True when the last sample was treated as double talk.
    frozen: bool = false,

    pub const Error = error{ InvalidTaps, InvalidStep } || std.mem.Allocator.Error;

    pub fn init(gpa: std.mem.Allocator, options: Options) Error!Aec {
        if (options.taps == 0) return error.InvalidTaps;
        if (options.step <= 0.0 or options.step >= 2.0) return error.InvalidStep;

        const weights = try gpa.alloc(f32, options.taps);
        errdefer gpa.free(weights);
        const history = try gpa.alloc(f32, options.taps);
        @memset(weights, 0.0);
        @memset(history, 0.0);

        return .{
            .options = options,
            .weights = weights,
            .history = history,
        };
    }

    pub fn deinit(self: *Aec, gpa: std.mem.Allocator) void {
        gpa.free(self.weights);
        gpa.free(self.history);
        self.* = undefined;
    }

    pub fn reset(self: *Aec) void {
        @memset(self.weights, 0.0);
        @memset(self.history, 0.0);
        self.pos = 0;
        self.mic_power = 0;
        self.echo_power = 0;
        self.error_power = 0;
        self.samples = 0;
        self.active_samples = 0;
        self.frozen = false;
    }

    /// Processes one sample. Returns the echo-cancelled microphone signal.
    pub fn process(self: *Aec, microphone: f32, reference: f32) f32 {
        const taps = self.options.taps;
        self.pos = if (self.pos + 1 == taps) 0 else self.pos + 1;
        self.history[self.pos] = reference;

        var estimate: f32 = 0;
        var power: f32 = 0;
        var index = self.pos;
        var i: usize = 0;
        while (i < taps) : (i += 1) {
            const sample = self.history[index];
            estimate += self.weights[i] * sample;
            power += sample * sample;
            index = if (index == 0) taps - 1 else index - 1;
        }

        const error_value = microphone - estimate;

        const alpha = self.options.power_smoothing;
        self.mic_power = alpha * self.mic_power + (1.0 - alpha) * microphone * microphone;
        self.echo_power = alpha * self.echo_power + (1.0 - alpha) * estimate * estimate;
        self.error_power = alpha * self.error_power + (1.0 - alpha) * error_value * error_value;
        self.samples += 1;
        if (@abs(reference) > 1e-4) self.active_samples += 1;

        // Give the filter a warm-up on real reference samples. At the start the
        // echo estimate is zero, so a naive ratio test would freeze adaptation
        // immediately; waiting for a few thousand active samples lets NLMS
        // converge before the near-end check is allowed to fire.
        const dtd_active = self.active_samples > @as(u64, taps) * 16;
        self.frozen = dtd_active and
            self.mic_power > self.options.double_talk_min_power and
            self.error_power > self.options.double_talk_error_ratio * self.mic_power;

        if (!self.frozen) {
            const normalization = power + self.options.regularization;
            const gain = self.options.step * error_value / normalization;
            index = self.pos;
            i = 0;
            while (i < taps) : (i += 1) {
                self.weights[i] += gain * self.history[index];
                index = if (index == 0) taps - 1 else index - 1;
            }
        }

        return error_value;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Deterministic uniform noise in [-1, 1). Good enough for a reproducible
/// adaptive-filter test and independent of the Zig random API.
fn nextNoise(state: *u32) f32 {
    state.* = state.* *% 1664525 +% 1013904223;
    const bits = state.* >> 8;
    return @as(f32, @floatFromInt(bits)) / 8_388_608.0 - 1.0;
}

fn meanSquare(samples: []const f32) f64 {
    var sum: f64 = 0;
    for (samples) |value| sum += @as(f64, value) * @as(f64, value);
    return if (samples.len == 0) 0 else sum / @as(f64, @floatFromInt(samples.len));
}

fn erleDb(mic: []const f32, residual: []const f32) f64 {
    const mic_power = meanSquare(mic);
    const residual_power = meanSquare(residual);
    if (residual_power <= 0) return 200.0;
    return 10.0 * std.math.log10(mic_power / residual_power);
}

test "converges on a delayed echo and cancels it" {
    const gpa = std.testing.allocator;
    const rate = 48_000;
    const seconds = 2.0;
    const total = @as(usize, @intFromFloat(rate * seconds));

    var aec = try Aec.init(gpa, .{
        .taps = 256,
        .step = 0.5,
        .double_talk_error_ratio = 0.3,
    });
    defer aec.deinit(gpa);

    var rng: u32 = 0x1234_5678;
    var mic = try gpa.alloc(f32, total);
    defer gpa.free(mic);
    var residual = try gpa.alloc(f32, total);
    defer gpa.free(residual);

    // White noise through two reflections: a direct path at 40 samples and a
    // weaker reflection at 73 samples. Both fit in 256 taps.
    var ref_history: [128]f32 = @splat(0.0);
    var n: usize = 0;
    while (n < total) : (n += 1) {
        const reference = nextNoise(&rng) * 0.4;
        ref_history[n % ref_history.len] = reference;
        const delayed40 = ref_history[(n + ref_history.len - 40) % ref_history.len];
        const delayed73 = ref_history[(n + ref_history.len - 73) % ref_history.len];
        const echo = 0.6 * delayed40 - 0.25 * delayed73;
        mic[n] = echo;
        residual[n] = aec.process(echo, reference);
    }

    // Skip 0.5 s of convergence; measure the next 1 s.
    const start = rate / 2;
    const end = start + rate;
    const measured_erle = erleDb(mic[start..end], residual[start..end]);
    try std.testing.expect(measured_erle > 18.0);

    // The weights must be finite and the canceller must be stable.
    for (aec.weights) |weight| try std.testing.expect(std.math.isFinite(weight));
}

test "double talk freezes adaptation instead of diverging" {
    const gpa = std.testing.allocator;
    const rate = 48_000;
    const seconds = 2.5;
    const total = @as(usize, @intFromFloat(rate * seconds));

    var aec = try Aec.init(gpa, .{
        .taps = 256,
        .step = 0.5,
        .double_talk_error_ratio = 0.3,
        .double_talk_min_power = 1e-5,
    });
    defer aec.deinit(gpa);

    var rng: u32 = 0x0bad_f00d;
    var ref_history: [128]f32 = @splat(0.0);
    var frozen_seen = false;
    var n: usize = 0;
    const near_start: usize = @intFromFloat(rate * 1.5);
    const near_end: usize = @intFromFloat(rate * 2.2);

    while (n < total) : (n += 1) {
        const reference = nextNoise(&rng) * 0.3;
        ref_history[n % ref_history.len] = reference;
        const delayed = ref_history[(n + ref_history.len - 40) % ref_history.len];
        var mic = 0.5 * delayed;
        if (n >= near_start and n < near_end) {
            // Loud near-end talker: the double-talk detector should fire.
            mic += 0.8 * @sin(2.0 * std.math.pi * 1000.0 * @as(f32, @floatFromInt(n)) / rate);
        }
        _ = aec.process(mic, reference);
        if (aec.frozen) frozen_seen = true;
    }

    try std.testing.expect(frozen_seen);
    for (aec.weights) |weight| try std.testing.expect(std.math.isFinite(weight));
}

test "reset clears the filter state" {
    const gpa = std.testing.allocator;
    var aec = try Aec.init(gpa, .{ .taps = 32 });
    defer aec.deinit(gpa);

    var rng: u32 = 7;
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        _ = aec.process(nextNoise(&rng), nextNoise(&rng));
    }
    try std.testing.expect(aec.samples > 0);

    aec.reset();
    try std.testing.expectEqual(@as(u64, 0), aec.samples);
    try std.testing.expectEqual(@as(u64, 0), aec.active_samples);
    try std.testing.expectEqual(@as(f32, 0.0), aec.weights[0]);
    try std.testing.expectEqual(@as(f32, 0.0), aec.history[0]);
}

test "zero taps and a bad step are rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidTaps, Aec.init(gpa, .{ .taps = 0 }));
    try std.testing.expectError(error.InvalidStep, Aec.init(gpa, .{ .step = 2.0 }));
}
