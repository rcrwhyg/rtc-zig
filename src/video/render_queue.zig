//! Bounded render queue with a drop policy and frame pacing.
//!
//! Reference: `davidapp/rtcbook/Common/Video/DRenderQueue.h/.cc`.
//!
//! The C++ version keeps one `std::deque` per view, a mutex and a condition
//! variable, and a thread that drains everything as fast as frames arrive.
//! That has no bound and no pacing: if rendering is slower than capture, the
//! queues grow and latency climbs without limit.
//!
//! This port keeps the two-view idea but adds what a real-time pipeline needs:
//!
//!   * a bounded queue, so memory and latency stay predictable;
//!   * an explicit drop policy — dropping the *oldest* frame is the right
//!     default for live video, because showing a stale frame is worse than
//!     skipping it;
//!   * `Pacer`, which targets a frame rate without accumulating drift.
//!
//! Waiting and waking come from `common/msg_queue.zig`, which in turn uses
//! `std.Io.Queue`, so this module adds no new synchronisation primitives.

const std = @import("std");
const msg_queue = @import("../common/msg_queue.zig");
const time = @import("../common/time.zig");
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;

/// What to discard when a producer pushes into a full queue.
pub const DropPolicy = enum {
    /// Discard the frame that has been waiting longest. Keeps latency low.
    oldest,
    /// Discard the frame that is arriving. Keeps the earliest frames, which
    /// matters when every frame must be shown, such as a file player.
    newest,
};

pub const Stats = struct {
    pushed: usize = 0,
    popped: usize = 0,
    /// Frames discarded by the `.oldest` policy.
    dropped_oldest: usize = 0,
    /// Frames discarded by the `.newest` policy.
    dropped_newest: usize = 0,
    /// Largest number of reserved post calls observed, including blocked
    /// producers. This can exceed the queue capacity.
    peak_in_flight: usize = 0,
    /// Accepted frames not yet received. Concurrent snapshots are approximate.
    pending: usize = 0,
};

pub const RenderQueue = struct {
    inner: msg_queue.Queue(Frame),
    gpa: std.mem.Allocator,
    policy: DropPolicy,
    dropped_oldest: std.atomic.Value(usize) = .init(0),
    dropped_newest: std.atomic.Value(usize) = .init(0),

    pub const Error = error{
        /// The queue has been closed.
        Closed,
        /// Capacity must be at least one.
        InvalidCapacity,
    };

    pub fn init(
        gpa: std.mem.Allocator,
        capacity: usize,
        policy: DropPolicy,
    ) (Error || std.mem.Allocator.Error)!RenderQueue {
        const inner = try msg_queue.Queue(Frame).init(gpa, capacity);
        return .{ .inner = inner, .gpa = gpa, .policy = policy };
    }

    /// Closes the queue, releases buffered frames, then frees the ring buffer.
    /// Producers and consumers must have stopped.
    pub fn deinit(self: *RenderQueue, io: std.Io) void {
        self.inner.close(io);
        while (self.inner.tryReceive(io)) |frame_value| {
            var frame = frame_value;
            frame.deinit();
        }
        self.inner.deinit();
        self.* = undefined;
    }

    /// Takes ownership of `frame`. When the queue is full the policy decides
    /// who is discarded; the discarded frame is freed here, never leaked.
    pub fn push(self: *RenderQueue, io: std.Io, frame: Frame) Error!void {
        var incoming = frame;

        while (true) {
            self.inner.tryPost(io, incoming) catch |err| switch (err) {
                error.Closed => {
                    incoming.deinit();
                    return error.Closed;
                },
                error.Full => {
                    switch (self.policy) {
                        .newest => {
                            _ = self.dropped_newest.fetchAdd(1, .monotonic);
                            incoming.deinit();
                            return;
                        },
                        .oldest => {
                            // Free the head, then retry. A consumer that took
                            // it first simply makes room and the retry wins.
                            if (self.inner.tryReceive(io)) |stale_value| {
                                var stale = stale_value;
                                stale.deinit();
                                _ = self.dropped_oldest.fetchAdd(1, .monotonic);
                            }
                            continue;
                        },
                    }
                },
            };

            // tryPost succeeded.
            return;
        }
    }

    /// Waits while the queue is full, dropping nothing. A decoder that must not
    /// skip frames should use this: the consumer's clock then provides
    /// backpressure instead of the producer guessing a wall-clock rate. On
    /// `error.Closed` or `error.Canceled`, ownership of `frame` is released.
    pub fn pushBlocking(self: *RenderQueue, io: std.Io, frame: Frame) (Error || std.Io.Cancelable)!void {
        self.inner.post(io, frame) catch |err| switch (err) {
            error.Closed => {
                var rejected = frame;
                rejected.deinit();
                return error.Closed;
            },
            error.Canceled => {
                var rejected = frame;
                rejected.deinit();
                return error.Canceled;
            },
        };
    }

    /// Waits until a frame is available. Returns null once closed and drained.
    pub fn pop(self: *RenderQueue, io: std.Io) std.Io.Cancelable!?Frame {
        return self.inner.receive(io);
    }

    /// Non-blocking variant of `pop`.
    pub fn tryPop(self: *RenderQueue, io: std.Io) ?Frame {
        return self.inner.tryReceive(io);
    }

    pub fn close(self: *RenderQueue, io: std.Io) void {
        self.inner.close(io);
    }

    /// Approximate number of reserved post calls, including blocked producers.
    pub fn inFlight(self: *const RenderQueue) usize {
        return self.inner.inFlight();
    }

    pub fn stats(self: *const RenderQueue) Stats {
        const inner_stats = self.inner.stats();
        return .{
            .pushed = inner_stats.posted,
            .popped = inner_stats.received,
            .dropped_oldest = self.dropped_oldest.load(.monotonic),
            .dropped_newest = self.dropped_newest.load(.monotonic),
            .peak_in_flight = inner_stats.peak_in_flight,
            .pending = inner_stats.posted -| inner_stats.received,
        };
    }
};

/// Frame-rate pacing that does not accumulate drift.
///
/// Each `wait` sleeps until the next slot. If rendering overran the slot, the
/// next slot is measured from *now* rather than from the missed deadline, so a
/// slow renderer produces a steady slower rate instead of a catch-up burst.
pub const Pacer = struct {
    interval: std.Io.Clock.Duration,
    next: std.Io.Clock.Timestamp,

    pub fn init(io: std.Io, fps: u32) Pacer {
        const interval: std.Io.Clock.Duration = if (fps == 0) .{
            .raw = .zero,
            .clock = .awake,
        } else .{
            .raw = .fromNanoseconds(@divTrunc(std.time.ns_per_s, @as(i96, fps))),
            .clock = .awake,
        };

        return .{ .interval = interval, .next = time.monotonic(io) };
    }

    /// Sleeps until the next slot and schedules the one after it.
    ///
    /// The schedule advances by exactly one interval per call, so coarse timer
    /// granularity produces jitter but not a wrong average rate. Only when the
    /// loop is more than a whole interval behind (a stalled process, a very
    /// slow timer) does it resynchronise, rather than replaying a burst.
    pub fn wait(self: *Pacer, io: std.Io) !void {
        const now = time.monotonic(io);
        const remaining = now.durationTo(self.next); // next - now
        if (remaining.raw.nanoseconds > 0) {
            try remaining.sleep(io);
        }

        self.next = self.next.addDuration(self.interval);

        const after = time.monotonic(io);
        if (self.next.durationTo(after).raw.nanoseconds > self.interval.raw.nanoseconds) {
            self.next = after;
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testIo(gpa: std.mem.Allocator, threaded: *std.Io.Threaded) std.Io {
    threaded.* = .init(gpa, .{});
    return threaded.io();
}

fn markerFrame(gpa: std.mem.Allocator, marker: u8) !Frame {
    var frame = try Frame.initBlank(gpa, 4, 4, .i420);
    frame.bytesMut()[0] = marker;
    return frame;
}

test "frames come back in order with their payload" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(gpa, &threaded);
    defer threaded.deinit();

    var queue = try RenderQueue.init(gpa, 4, .oldest);
    defer queue.deinit(io);

    for ([_]u8{ 1, 2, 3 }) |marker| {
        try queue.push(io, try markerFrame(gpa, marker));
    }

    for ([_]u8{ 1, 2, 3 }) |expected| {
        var frame = (try queue.pop(io)).?;
        defer frame.deinit();
        try std.testing.expectEqual(expected, frame.bytes()[0]);
    }

    // An open, empty queue blocks; null only means "closed and drained".
    queue.close(io);
    try std.testing.expect((try queue.pop(io)) == null);
}

test "drop-oldest keeps the newest frames" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(gpa, &threaded);
    defer threaded.deinit();

    var queue = try RenderQueue.init(gpa, 2, .oldest);
    defer queue.deinit(io);

    for ([_]u8{ 1, 2, 3 }) |marker| {
        try queue.push(io, try markerFrame(gpa, marker));
    }

    // 1 was discarded to make room for 3.
    var first = (try queue.pop(io)).?;
    defer first.deinit();
    try std.testing.expectEqual(@as(u8, 2), first.bytes()[0]);

    var second = (try queue.pop(io)).?;
    defer second.deinit();
    try std.testing.expectEqual(@as(u8, 3), second.bytes()[0]);

    const stats = queue.stats();
    try std.testing.expectEqual(@as(usize, 3), stats.pushed);
    try std.testing.expectEqual(@as(usize, 1), stats.dropped_oldest);
    try std.testing.expectEqual(@as(usize, 0), stats.dropped_newest);
}

test "drop-newest keeps the earliest frames" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(gpa, &threaded);
    defer threaded.deinit();

    var queue = try RenderQueue.init(gpa, 2, .newest);
    defer queue.deinit(io);

    for ([_]u8{ 1, 2, 3 }) |marker| {
        try queue.push(io, try markerFrame(gpa, marker));
    }

    var first = (try queue.pop(io)).?;
    defer first.deinit();
    try std.testing.expectEqual(@as(u8, 1), first.bytes()[0]);

    var second = (try queue.pop(io)).?;
    defer second.deinit();
    try std.testing.expectEqual(@as(u8, 2), second.bytes()[0]);

    const stats = queue.stats();
    try std.testing.expectEqual(@as(usize, 2), stats.pushed);
    try std.testing.expectEqual(@as(usize, 1), stats.dropped_newest);
}

const BlockingPush = struct {
    queue: *RenderQueue,
    io: std.Io,
    frame: ?Frame = null,
    pushed: std.atomic.Value(bool) = .init(false),

    fn run(self: *BlockingPush) void {
        self.queue.pushBlocking(self.io, self.frame.?) catch {};
        self.pushed.store(true, .release);
    }
};

test "blocking push waits for the consumer instead of dropping" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(gpa, &threaded);
    defer threaded.deinit();

    var queue = try RenderQueue.init(gpa, 1, .oldest);
    defer queue.deinit(io);

    try queue.pushBlocking(io, try markerFrame(gpa, 1));

    var ctx: BlockingPush = .{
        .queue = &queue,
        .io = io,
        .frame = try markerFrame(gpa, 2),
    };
    const thread = try std.Thread.spawn(.{}, BlockingPush.run, .{&ctx});

    // The only slot is occupied, so the second push must not complete yet.
    try time.sleepMilliseconds(io, 20);
    try std.testing.expect(!ctx.pushed.load(.acquire));

    var first = (try queue.pop(io)).?;
    defer first.deinit();
    try std.testing.expectEqual(@as(u8, 1), first.bytes()[0]);

    thread.join();
    try std.testing.expect(ctx.pushed.load(.acquire));

    var second = (try queue.pop(io)).?;
    defer second.deinit();
    try std.testing.expectEqual(@as(u8, 2), second.bytes()[0]);

    const stats = queue.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.dropped_oldest + stats.dropped_newest);
}

test "closing rejects further pushes and ends the pop stream" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(gpa, &threaded);
    defer threaded.deinit();

    var queue = try RenderQueue.init(gpa, 2, .oldest);
    defer queue.deinit(io);

    const buffered = try markerFrame(gpa, 9);
    try queue.push(io, buffered);

    queue.close(io);

    // Buffered frames are still delivered.
    var frame = (try queue.pop(io)).?;
    defer frame.deinit();
    try std.testing.expectEqual(@as(u8, 9), frame.bytes()[0]);

    try std.testing.expect((try queue.pop(io)) == null);

    // The frame passed to a rejected push is freed by push itself.
    try std.testing.expectError(error.Closed, queue.push(io, try markerFrame(gpa, 10)));
}

test "zero capacity is rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidCapacity, RenderQueue.init(gpa, 0, .oldest));
}

test "pacer targets the requested interval" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(gpa, &threaded);
    defer threaded.deinit();

    var pacer = Pacer.init(io, 50); // 20 ms
    var watch = time.Stopwatch.start(io);

    var i: usize = 0;
    while (i < 3) : (i += 1) {
        try pacer.wait(io);
    }

    const elapsed = watch.elapsedMilliseconds(io);
    try std.testing.expect(elapsed >= 40); // at least two full intervals
    try std.testing.expect(elapsed < 2_000);
}

test "pacer does not accumulate debt after an overrun" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(gpa, &threaded);
    defer threaded.deinit();

    var pacer = Pacer.init(io, 100); // 10 ms
    try time.sleepMilliseconds(io, 50); // simulate a slow render

    // The next wait must not try to catch up on five missed slots.
    var watch = time.Stopwatch.start(io);
    try pacer.wait(io);
    try std.testing.expect(watch.elapsedMilliseconds(io) < 45);
}

test "pacer keeps the average rate over many frames" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(gpa, &threaded);
    defer threaded.deinit();

    // 25 ms per frame, 8 frames: the schedule spans 200 ms. Coarse platform
    // timers add jitter, so bound the total loosely around that.
    var pacer = Pacer.init(io, 40);
    var watch = time.Stopwatch.start(io);
    var i: usize = 0;
    while (i < 8) : (i += 1) try pacer.wait(io);

    const elapsed = watch.elapsedMilliseconds(io);
    try std.testing.expect(elapsed >= 150);
    try std.testing.expect(elapsed < 900);
}
