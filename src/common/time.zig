//! Monotonic and wall-clock time.
//!
//! Zig 0.17 removed the usable parts of `std.time`: clocks now live in
//! `std.Io` and every read takes an `io`. This module is the counterpart of
//! `Common/Base/DTime.*` and `DTimer.*`, with two deliberate differences:
//!
//!   * wire and media timestamps remain `std.Io.Timestamp` nanoseconds, while
//!     clock helpers use `std.Io.Clock.Timestamp` to preserve clock identity;
//!     neither is a `u64` CPU-cycle count, which is not portable, not comparable
//!     between cores, and needs a calibrated frequency to convert;
//!   * a timer is an instance (`Stopwatch`), not a global array indexed by
//!     `int`. `DTimer` stores its marks in file-scope arrays, so two
//!     independent measurements cannot use the same program.
//!
//! Reference: `davidapp/rtcbook/Common/Base/DTime.cpp`, `davidapp/rtcbook/Common/Base/DTimer.cpp`.

const std = @import("std");

pub const Timestamp = std.Io.Timestamp;
pub const ClockTimestamp = std.Io.Clock.Timestamp;
pub const Duration = std.Io.Duration;

/// The NTP era starts at 1900-01-01, the Unix era at 1970-01-01.
pub const ntp_epoch_offset_seconds: i64 = 2_208_988_800;

/// Monotonic reading: never goes backwards, unaffected by wall-clock changes.
/// Use this for timeouts, intervals and frame pacing.
pub fn monotonic(io: std.Io) ClockTimestamp {
    return ClockTimestamp.now(io, .awake);
}

/// Wall-clock reading since the Unix epoch. Use this for display and for
/// timestamps that leave the process.
pub fn wall(io: std.Io) ClockTimestamp {
    return ClockTimestamp.now(io, .real);
}

/// Wall clock expressed in the NTP era, matching `DTime::GetTimeStamp_ntp`.
pub fn ntp(io: std.Io) ClockTimestamp {
    const offset: std.Io.Clock.Duration = .{
        .raw = Duration.fromSeconds(ntp_epoch_offset_seconds),
        .clock = .real,
    };
    return wall(io).addDuration(offset);
}

/// Time elapsed since `start` on the monotonic clock.
pub fn elapsedSince(io: std.Io, start: ClockTimestamp) Duration {
    // `durationTo(from, to)` returns `to - from`.
    return start.durationTo(monotonic(io)).raw;
}

/// Waits using `io` for `milliseconds`. Non-positive values return immediately,
/// which keeps pacing loops free of special cases.
pub fn sleepMilliseconds(io: std.Io, milliseconds: i64) !void {
    if (milliseconds <= 0) return;
    try io.sleep(Duration.fromMilliseconds(milliseconds), .awake);
}

/// Waits until a monotonic-clock `deadline`. Returns immediately if the deadline
/// has already passed.
pub fn sleepUntil(io: std.Io, deadline: ClockTimestamp) !void {
    const remaining = monotonic(io).durationTo(deadline);
    if (remaining.raw.nanoseconds <= 0) return;
    try remaining.sleep(io);
}

/// The deadline `milliseconds` from now, for use with `sleepUntil`.
pub fn deadlineIn(io: std.Io, milliseconds: i64) ClockTimestamp {
    const duration: std.Io.Clock.Duration = .{
        .raw = Duration.fromMilliseconds(milliseconds),
        .clock = .awake,
    };
    return monotonic(io).addDuration(duration);
}

/// Monotonic stopwatch. Replaces `DTimer`'s indexed marks.
///
/// ```zig
/// var watch = time.Stopwatch.start(io);
/// // ... work ...
/// const ms = watch.elapsedMilliseconds(io);
/// ```
pub const Stopwatch = struct {
    started: ClockTimestamp,

    pub fn start(io: std.Io) Stopwatch {
        return .{ .started = monotonic(io) };
    }

    /// Time since the last `start` or `lap`, without restarting.
    pub fn elapsed(self: Stopwatch, io: std.Io) Duration {
        return self.started.durationTo(monotonic(io)).raw;
    }

    pub fn elapsedMicroseconds(self: Stopwatch, io: std.Io) i64 {
        return self.elapsed(io).toMicroseconds();
    }

    pub fn elapsedMilliseconds(self: Stopwatch, io: std.Io) i64 {
        return self.elapsed(io).toMilliseconds();
    }

    /// Time since the last `start` or `lap`, then restarts the watch.
    /// Equivalent to `DTimer::Stop` followed by `DTimer::Start`.
    pub fn lap(self: *Stopwatch, io: std.Io) Duration {
        const now = monotonic(io);
        const result = self.started.durationTo(now).raw;
        self.started = now;
        return result;
    }

    /// Restarts without reporting the previous interval.
    pub fn reset(self: *Stopwatch, io: std.Io) void {
        self.started = monotonic(io);
    }
};

test "monotonic never goes backwards" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var previous = monotonic(io);
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        const now = monotonic(io);
        try std.testing.expect(previous.durationTo(now).raw.nanoseconds >= 0);
        previous = now;
    }

    try std.testing.expectEqual(std.Io.Clock.awake, previous.clock);
    try std.testing.expect(elapsedSince(io, previous).nanoseconds >= 0);
}

test "wall clock is near the Unix epoch and NTP is offset by 70 years" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Somewhere after 2024-01-01 and before the test suite rots.
    const wall_now = wall(io);
    const ntp_now = ntp(io);
    const seconds = wall_now.raw.toSeconds();
    try std.testing.expect(seconds > 1_704_067_200);
    try std.testing.expect(seconds < 4_102_444_800);

    try std.testing.expectEqual(std.Io.Clock.real, wall_now.clock);
    const delta = ntp_now.raw.toSeconds() - wall_now.raw.toSeconds();
    // Two separate clock reads, so allow a one-second boundary race.
    try std.testing.expect(delta >= ntp_epoch_offset_seconds - 1);
    try std.testing.expect(delta <= ntp_epoch_offset_seconds + 1);
}

test "stopwatch measures real time and lap resets it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var watch = Stopwatch.start(io);
    try sleepMilliseconds(io, 20);

    const elapsed = watch.elapsedMilliseconds(io);
    // Sleep granularity differs per platform, so only bound it loosely.
    try std.testing.expect(elapsed >= 10);
    try std.testing.expect(elapsed < 30_000);

    const first = watch.lap(io);
    try std.testing.expect(first.toMilliseconds() >= 10);

    // The lap restarted the watch, so the next interval is much shorter.
    const second = watch.elapsedMilliseconds(io);
    try std.testing.expect(second < first.toMilliseconds());
}

test "sleep helpers return immediately for past deadlines" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var watch = Stopwatch.start(io);
    try sleepMilliseconds(io, 0);
    try sleepMilliseconds(io, -5);

    const one_second: std.Io.Clock.Duration = .{
        .raw = Duration.fromSeconds(1),
        .clock = .awake,
    };
    const past = monotonic(io).subDuration(one_second);
    try sleepUntil(io, past);

    try std.testing.expect(watch.elapsedMilliseconds(io) < 30_000);
}

test "deadlineIn is in the future" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const deadline = deadlineIn(io, 60_000);
    try std.testing.expectEqual(std.Io.Clock.awake, deadline.clock);
    try std.testing.expect(monotonic(io).durationTo(deadline).raw.nanoseconds > 0);
}
