//! Delay/loss congestion signals and a target-bitrate controller.
//!
//! The two signals follow the structure Google Congestion Control uses: a
//! delay trend (is the queue growing?) and a loss fraction. Their combination
//! drives an AIMD estimate of the available bitrate. The estimator here is
//! deliberately simpler than GCC: it measures the slope of one-way delay over
//! a media-time window instead of running a trendline filter, and it exposes
//! every decision so lessons can inspect it.
//!
//! `observationsFromTwcc` bridges the TOC ch7 RTCP feedback module to these
//! estimators.

const std = @import("std");
const rtcp_fb = @import("rtcp_fb.zig");

pub const Signal = enum { underuse, normal, overuse };

// ---------------------------------------------------------------------------
// Delay
// ---------------------------------------------------------------------------

pub const DelayEstimator = struct {
    /// Accumulated delay variation and media time in the current window.
    window_delay_ms: f64 = 0,
    window_send_ms: f64 = 0,
    /// Window length in media time.
    window_ms: f64 = 200,
    /// Queue growth above this (ms of delay per second of media time) is
    /// congestion. GCC's trendline uses an adaptive threshold.
    threshold_ms_per_s: f64 = 12.5,
    /// Exponential average of the per-window slope.
    smoothed_slope_ms_per_s: f64 = 0,
    /// Slope of the window that closed most recently, in ms per second.
    last_slope: f64 = 0,

    pub fn reset(self: *DelayEstimator) void {
        self.window_delay_ms = 0;
        self.window_send_ms = 0;
        self.smoothed_slope_ms_per_s = 0;
        self.last_slope = 0;
    }

    /// Feeds one inter-packet pair. `send_delta_ms` is the send-time gap and
    /// `arrival_delta_ms` the receive-time gap for the same two packets.
    pub fn update(self: *DelayEstimator, send_delta_ms: f64, arrival_delta_ms: f64) Signal {
        if (send_delta_ms <= 0) return .normal;

        self.window_delay_ms += arrival_delta_ms - send_delta_ms;
        self.window_send_ms += send_delta_ms;
        if (self.window_send_ms < self.window_ms) return .normal;

        const slope = self.window_delay_ms / self.window_send_ms * 1000.0;
        self.last_slope = slope;
        self.smoothed_slope_ms_per_s = 0.5 * self.smoothed_slope_ms_per_s + 0.5 * slope;
        self.window_delay_ms = 0;
        self.window_send_ms = 0;

        if (self.smoothed_slope_ms_per_s > self.threshold_ms_per_s) return .overuse;
        if (self.smoothed_slope_ms_per_s < -self.threshold_ms_per_s) return .underuse;
        return .normal;
    }
};

// ---------------------------------------------------------------------------
// Loss
// ---------------------------------------------------------------------------

pub const LossEstimator = struct {
    pub const window_size = 200;

    samples: [window_size]bool = @splat(false),
    count: usize = 0,
    index: usize = 0,

    pub fn record(self: *LossEstimator, lost: bool) void {
        self.samples[self.index] = lost;
        self.index = (self.index + 1) % window_size;
        if (self.count < window_size) self.count += 1;
    }

    pub fn fraction(self: *const LossEstimator) f64 {
        if (self.count == 0) return 0;
        var lost: usize = 0;
        for (self.samples[0..self.count]) |sample| {
            if (sample) lost += 1;
        }
        return @as(f64, @floatFromInt(lost)) / @as(f64, @floatFromInt(self.count));
    }

    pub fn reset(self: *LossEstimator) void {
        self.count = 0;
        self.index = 0;
        self.samples = @splat(false);
    }
};

// ---------------------------------------------------------------------------
// Bandwidth estimate
// ---------------------------------------------------------------------------

pub const Decision = enum { decrease, hold, increase };

pub const Update = struct {
    decision: Decision,
    previous_bps: f64,
    current_bps: f64,
};

pub const BandwidthEstimator = struct {
    target_bps: f64,
    min_bps: f64 = 100_000,
    max_bps: f64 = 5_000_000,
    decrease_factor: f64 = 0.85,
    increase_fraction: f64 = 0.05,
    min_step_bps: f64 = 5_000,
    loss_high: f64 = 0.10,
    loss_low: f64 = 0.02,

    pub fn init(initial_bps: f64) BandwidthEstimator {
        return .{ .target_bps = initial_bps };
    }

    pub fn onFeedback(self: *BandwidthEstimator, delay: Signal, loss: f64) Update {
        const previous = self.target_bps;
        var decision: Decision = .hold;

        if (delay == .overuse or loss > self.loss_high) {
            self.target_bps = @max(self.min_bps, self.target_bps * self.decrease_factor);
            decision = .decrease;
        } else if (delay == .normal and loss < self.loss_low) {
            const step = @max(self.min_step_bps, self.target_bps * self.increase_fraction);
            self.target_bps = @min(self.max_bps, self.target_bps + step);
            decision = .increase;
        }

        return .{
            .decision = decision,
            .previous_bps = previous,
            .current_bps = self.target_bps,
        };
    }
};

// ---------------------------------------------------------------------------
// TWCC bridge
// ---------------------------------------------------------------------------

pub const SendRecord = struct {
    sequence: u16,
    send_ms: f64,
};

pub const Observation = struct {
    sequence: u16,
    send_ms: f64,
    arrival_ms: f64,
};

/// Converts a TWCC report into (send, arrival) pairs. `reference_ms` is the
/// report's reference time converted to milliseconds (64 ms units on the
/// wire). Packets absent from `history` are skipped.
pub fn observationsFromTwcc(
    gpa: std.mem.Allocator,
    history: []const SendRecord,
    twcc: *const rtcp_fb.Twcc,
    reference_ms: f64,
    out: *std.ArrayList(Observation),
) !void {
    for (twcc.statuses, 0..) |status, index| {
        if (status == 0) continue;
        const offset = twcc.arrivalOffset(index) orelse continue;
        const sequence = twcc.base_sequence +% @as(u16, @intCast(index));

        for (history) |record| {
            if (record.sequence == sequence) {
                try out.append(gpa, .{
                    .sequence = sequence,
                    .send_ms = record.send_ms,
                    .arrival_ms = reference_ms + @as(f64, @floatFromInt(offset)) * 0.25,
                });
                break;
            }
        }
    }
}

/// Feeds consecutive observations into a delay estimator.
pub fn feedDelay(estimator: *DelayEstimator, observations: []const Observation) Signal {
    var signal: Signal = .normal;
    if (observations.len < 2) return signal;

    var previous = observations[0];
    for (observations[1..]) |current| {
        const send_delta = current.send_ms - previous.send_ms;
        const arrival_delta = current.arrival_ms - previous.arrival_ms;
        const result = estimator.update(send_delta, arrival_delta);
        if (result != .normal) signal = result;
        previous = current;
    }
    return signal;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "delay estimator detects a growing queue" {
    var estimator = DelayEstimator{};
    var result: Signal = .normal;

    // 200 ms of media time per two samples, growing by 2 ms per 100 ms.
    var window: usize = 0;
    while (window < 4) : (window += 1) {
        result = estimator.update(100, 102);
        try std.testing.expectEqual(Signal.normal, result);
        result = estimator.update(100, 102);
        if (window == 0) {
            try std.testing.expectEqual(Signal.normal, result);
        } else {
            try std.testing.expectEqual(Signal.overuse, result);
        }
    }

    // A draining queue reports underuse after the smoothed slope settles.
    estimator.reset();
    _ = estimator.update(100, 98);
    try std.testing.expectEqual(Signal.normal, estimator.update(100, 98));
    _ = estimator.update(100, 98);
    const under = estimator.update(100, 98);
    try std.testing.expectEqual(Signal.underuse, under);
}

test "loss estimator reports the windowed fraction" {
    var estimator = LossEstimator{};
    for (0..100) |index| estimator.record(index % 20 == 0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.05), estimator.fraction(), 0.0001);

    estimator.reset();
    estimator.record(true);
    estimator.record(false);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), estimator.fraction(), 0.0001);
}

test "bandwidth estimator applies AIMD and clamps" {
    var estimator = BandwidthEstimator.init(1_000_000);

    const decrease = estimator.onFeedback(.overuse, 0.0);
    try std.testing.expectEqual(Decision.decrease, decrease.decision);
    try std.testing.expectApproxEqAbs(@as(f64, 850_000), estimator.target_bps, 1);

    const increase = estimator.onFeedback(.normal, 0.0);
    try std.testing.expectEqual(Decision.increase, increase.decision);
    try std.testing.expect(estimator.target_bps > 850_000);

    const hold = estimator.onFeedback(.normal, 0.05);
    try std.testing.expectEqual(Decision.hold, hold.decision);

    estimator.target_bps = estimator.min_bps;
    _ = estimator.onFeedback(.overuse, 0.0);
    try std.testing.expectEqual(estimator.min_bps, estimator.target_bps);

    estimator.target_bps = estimator.max_bps;
    _ = estimator.onFeedback(.normal, 0.0);
    try std.testing.expectEqual(estimator.max_bps, estimator.target_bps);
}

test "TWCC observations pair sequence numbers with send times" {
    const gpa = std.testing.allocator;

    var statuses = [_]u8{ 1, 1, 0, 1 };
    var deltas = [_]i32{ 0, 4, 0, 8 };
    const twcc = rtcp_fb.Twcc{
        .base_sequence = 100,
        .status_count = 4,
        .reference_time = 0,
        .feedback_packet_count = 1,
        .statuses = &statuses,
        .deltas = &deltas,
    };

    const history = [_]SendRecord{
        .{ .sequence = 100, .send_ms = 10 },
        .{ .sequence = 101, .send_ms = 20 },
        .{ .sequence = 102, .send_ms = 30 },
        .{ .sequence = 103, .send_ms = 40 },
    };

    var observations: std.ArrayList(Observation) = .empty;
    defer observations.deinit(gpa);
    try observationsFromTwcc(gpa, &history, &twcc, 1000, &observations);

    try std.testing.expectEqual(@as(usize, 3), observations.items.len);
    try std.testing.expectEqual(@as(u16, 100), observations.items[0].sequence);
    try std.testing.expectApproxEqAbs(@as(f64, 1000.0), observations.items[0].arrival_ms, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1001.0), observations.items[1].arrival_ms, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1003.0), observations.items[2].arrival_ms, 0.001);

    var estimator = DelayEstimator{};
    const signal = feedDelay(&estimator, observations.items);
    try std.testing.expectEqual(Signal.normal, signal);
}

test "delay estimator ignores non-positive send gaps" {
    var estimator = DelayEstimator{};

    // Zero and negative gaps would divide by zero or invert the slope.
    try std.testing.expectEqual(Signal.normal, estimator.update(0, 50));
    try std.testing.expectEqual(Signal.normal, estimator.update(-5, 50));
    try std.testing.expectEqual(@as(f64, 0), estimator.window_delay_ms);
    try std.testing.expectEqual(@as(f64, 0), estimator.window_send_ms);

    // Two 1 ms-per-100 ms samples close a 200 ms window: the raw slope is
    // 10 ms/s and the exponential average is 5 ms/s. A threshold of exactly 5
    // is not congestion because the check is `>`.
    estimator.threshold_ms_per_s = 5;
    _ = estimator.update(100, 101);
    const at_threshold = estimator.update(100, 101);
    try std.testing.expectEqual(Signal.normal, at_threshold);
    try std.testing.expectApproxEqAbs(@as(f64, 5), estimator.smoothed_slope_ms_per_s, 0.0001);

    // Doubling the growth (2 ms per 100 ms) doubles the smoothed slope to
    // 10 ms/s, which crosses the same threshold.
    estimator.reset();
    _ = estimator.update(100, 102);
    try std.testing.expectEqual(Signal.overuse, estimator.update(100, 102));
}

test "bandwidth estimator boundaries sit between the two thresholds" {
    var estimator = BandwidthEstimator.init(1_000_000);

    // `loss > loss_high` decreases, so exactly 10% holds.
    const exactly_high = estimator.onFeedback(.normal, 0.10);
    try std.testing.expectEqual(Decision.hold, exactly_high.decision);
    try std.testing.expectApproxEqAbs(@as(f64, 1_000_000), estimator.target_bps, 1);

    // `loss < loss_low` increases, so exactly 2% holds.
    const exactly_low = estimator.onFeedback(.normal, 0.02);
    try std.testing.expectEqual(Decision.hold, exactly_low.decision);

    // Underuse alone neither increases nor decreases.
    const underuse = estimator.onFeedback(.underuse, 0.0);
    try std.testing.expectEqual(Decision.hold, underuse.decision);

    // A single loss above the high threshold is enough to decrease.
    const above_high = estimator.onFeedback(.normal, 0.1001);
    try std.testing.expectEqual(Decision.decrease, above_high.decision);

    // An overuse signal decreases even with no loss.
    const overuse = estimator.onFeedback(.overuse, 0.0);
    try std.testing.expectEqual(Decision.decrease, overuse.decision);
    try std.testing.expect(estimator.target_bps >= estimator.min_bps);
}

test "loss estimator uses a sliding window" {
    var estimator = LossEstimator{};
    try std.testing.expectApproxEqAbs(@as(f64, 0), estimator.fraction(), 0.0001);

    // Fill the whole window with losses: the fraction saturates at 1.
    for (0..LossEstimator.window_size) |_| estimator.record(true);
    try std.testing.expectApproxEqAbs(@as(f64, 1), estimator.fraction(), 0.0001);

    // One more clean sample wraps around and replaces the oldest loss.
    estimator.record(false);
    try std.testing.expectApproxEqAbs(
        @as(f64, 199.0) / 200.0,
        estimator.fraction(),
        0.0001,
    );
}
