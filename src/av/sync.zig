//! Audio-master A/V timing.
//!
//! Provenance: toc-topic (5.1.3 A/V synchronization) + project-original.
//! Two pieces are shared by lessons that line video up with sound:
//!
//!   * `AudioClock` turns the number of frames handed to a render device into
//!     an estimated playhead. The device's sample clock is the master because
//!     people notice an audio gap or a pitch change more than a late frame.
//!   * `Scheduler` decides, for one video frame, whether to wait, present or
//!     drop it. Dropping is what keeps a slow display from accumulating
//!     latency; waiting is what prevents showing a frame early.
//!
//! Both work in `std.Io.Timestamp` nanoseconds, the same unit as `Frame.pts`.
//!
//! The audio playhead is an estimate: a render backend fills one buffer ahead
//! of what the device is playing, so the position is accurate to about one
//! buffer duration. That is well below the threshold where lip-sync errors
//! become visible, and the lessons report the error instead of hiding it.

const std = @import("std");

pub const Timestamp = std.Io.Timestamp;
pub const Duration = std.Io.Duration;

/// What to do with the frame at the head of the queue.
pub const Decision = enum {
    /// The frame is not due yet; sleep and look again.
    wait,
    /// The frame is due (or acceptably close); show it.
    present,
    /// The frame is too far behind the master; skip it.
    drop,
};

pub const Scheduler = struct {
    /// How early a frame may be presented. A small positive value absorbs
    /// timer granularity; zero is the strict reading.
    early_tolerance: Duration = .fromMilliseconds(5),
    /// A frame later than this is skipped instead of shown. Too small causes
    /// visible stutter, too large lets latency build up.
    late_drop: Duration = .fromMilliseconds(100),

    pub fn init(early_tolerance: Duration, late_drop: Duration) Scheduler {
        return .{ .early_tolerance = early_tolerance, .late_drop = late_drop };
    }

    /// `media_pts` is the frame's presentation time on the media timeline;
    /// `master` is the current position of the master clock, on the same
    /// timeline.
    pub fn decide(self: Scheduler, media_pts: Timestamp, master: Timestamp) Decision {
        const late = media_pts.durationTo(master); // master - pts
        if (late.nanoseconds > self.late_drop.nanoseconds) return .drop;
        if (late.nanoseconds < -self.early_tolerance.nanoseconds) return .wait;
        return .present;
    }

    /// How long to sleep before the frame becomes due. Zero when it is due or
    /// already late.
    pub fn waitRemaining(self: Scheduler, media_pts: Timestamp, master: Timestamp) Duration {
        _ = self;
        const remaining = master.durationTo(media_pts); // pts - master
        return if (remaining.nanoseconds > 0) remaining else .zero;
    }
};

pub const AudioClock = struct {
    /// Nominal device rate, in frames per second.
    sample_rate: u32,
    /// Frames the backend has already queued in the device buffer. The first
    /// callbacks have not reached the speakers yet, so subtract them.
    buffer_frames: u32,

    pub fn init(sample_rate: u32, buffer_frames: u32) AudioClock {
        return .{ .sample_rate = sample_rate, .buffer_frames = buffer_frames };
    }

    /// Estimated playback position for `frames_written` frames handed to the
    /// device since playback started.
    pub fn position(self: AudioClock, frames_written: u64) Timestamp {
        if (self.sample_rate == 0) return Timestamp.zero;
        const played = frames_written -| self.buffer_frames;
        const nanos = @divTrunc(
            @as(i96, @intCast(played)) * @as(i96, std.time.ns_per_s),
            @as(i96, @intCast(self.sample_rate)),
        );
        return Timestamp.fromNanoseconds(nanos);
    }
};

/// Position on the media timeline, from the start of playback.
pub fn mediaTimestamp(index: usize, frame_duration: Duration) Timestamp {
    return Timestamp.fromNanoseconds(
        @as(i96, @intCast(index)) * frame_duration.nanoseconds,
    );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "audio clock subtracts the queued buffer and converts frames" {
    const clock = AudioClock.init(48_000, 0);
    try std.testing.expectEqual(@as(i96, 0), clock.position(0).nanoseconds);
    try std.testing.expectEqual(@as(i96, 1_000_000_000), clock.position(48_000).nanoseconds);

    const buffered = AudioClock.init(48_000, 480);
    // The first 480 frames are still in the device buffer, not audible yet.
    try std.testing.expectEqual(@as(i96, 0), buffered.position(480).nanoseconds);
    try std.testing.expectEqual(@as(i96, 20_000_000), buffered.position(1440).nanoseconds);
    // A device that has written less than one buffer cannot be playing ahead.
    try std.testing.expectEqual(@as(i96, 0), buffered.position(0).nanoseconds);

    const unknown = AudioClock.init(0, 0);
    try std.testing.expectEqual(@as(i96, 0), unknown.position(1234).nanoseconds);
}

test "scheduler waits, presents and drops" {
    const scheduler = Scheduler.init(
        .fromMilliseconds(5),
        .fromMilliseconds(100),
    );

    const pts = Timestamp.fromNanoseconds(1_000_000_000);
    const early = Timestamp.fromNanoseconds(900_000_000);
    const due = Timestamp.fromNanoseconds(1_002_000_000);
    const late = Timestamp.fromNanoseconds(1_050_000_000);
    const stale = Timestamp.fromNanoseconds(1_200_000_000);

    try std.testing.expectEqual(Decision.wait, scheduler.decide(pts, early));
    try std.testing.expectEqual(Decision.present, scheduler.decide(pts, due));
    try std.testing.expectEqual(Decision.present, scheduler.decide(pts, late));
    try std.testing.expectEqual(Decision.drop, scheduler.decide(pts, stale));

    try std.testing.expectEqual(
        @as(i96, 100_000_000),
        scheduler.waitRemaining(pts, early).nanoseconds,
    );
    try std.testing.expectEqual(@as(i96, 0), scheduler.waitRemaining(pts, late).nanoseconds);
}

test "media timestamps advance by the frame duration" {
    const duration = Duration.fromNanoseconds(33_333_000);
    try std.testing.expectEqual(@as(i96, 0), mediaTimestamp(0, duration).nanoseconds);
    try std.testing.expectEqual(@as(i96, 33_333_000), mediaTimestamp(1, duration).nanoseconds);
    try std.testing.expectEqual(@as(i96, 99_999_000), mediaTimestamp(3, duration).nanoseconds);
}
