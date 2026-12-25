//! Leaky-bucket pacer for media packets.
//!
//! The pacer spreads packets at the target rate while allowing a small burst,
//! so a video key frame does not create a line-rate spike. Time is supplied by
//! the caller in milliseconds, which keeps the logic testable without clocks.

const std = @import("std");

pub const Pacer = struct {
    /// Target rate in bits per second. Always positive.
    rate_bps: f64,
    /// Virtual time at which the next packet may leave.
    next_free_ms: f64 = 0,
    /// Credit that may accumulate while idle. A key frame can use it.
    burst_ms: f64 = 5,

    pub fn init(rate_bps: f64) Pacer {
        return .{ .rate_bps = @max(rate_bps, 1) };
    }

    pub fn setRate(self: *Pacer, rate_bps: f64) void {
        self.rate_bps = @max(rate_bps, 1);
    }

    /// Returns the departure time for `bytes` and advances the bucket.
    pub fn schedule(self: *Pacer, now_ms: f64, bytes: usize) f64 {
        const at = @max(now_ms, self.next_free_ms);
        self.next_free_ms = at + @as(f64, @floatFromInt(bytes)) * 8.0 * 1000.0 / self.rate_bps;

        const earliest = now_ms - self.burst_ms;
        if (self.next_free_ms < earliest) self.next_free_ms = earliest;
        return at;
    }

    /// Time until the bucket can send `bytes` without queueing behind others.
    pub fn waitMs(self: *const Pacer, now_ms: f64, bytes: usize) f64 {
        _ = bytes;
        return @max(0, self.next_free_ms - now_ms);
    }
};

test "pacer spaces packets at the target rate" {
    var pacer = Pacer.init(1_000_000); // 1 Mbit/s
    const first = pacer.schedule(0, 1200);
    const second = pacer.schedule(0, 1200);
    const third = pacer.schedule(0, 1200);

    try std.testing.expectEqual(@as(f64, 0), first);
    try std.testing.expectApproxEqAbs(@as(f64, 9.6), second, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 19.2), third, 0.001);
}

test "pacer keeps the rate after a rate change" {
    var pacer = Pacer.init(2_000_000);
    _ = pacer.schedule(100, 1000);
    pacer.setRate(1_000_000);
    const next = pacer.schedule(100, 1000);
    try std.testing.expectApproxEqAbs(@as(f64, 104.0), next, 0.001); // 1000 B at 2 Mbit/s
}
