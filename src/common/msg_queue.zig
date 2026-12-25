//! Bounded, typed message queue with close semantics and counters.
//!
//! `std.Io.Queue(T)` already blocks and wakes correctly, so this module does not
//! reimplement that machinery. It adds the three things a message pump needs
//! which the standard queue does not provide:
//!
//!   * a non-blocking `tryPost` with an explicit `error.Full`, so a producer
//!     can drop instead of stalling (the upstream send queue has the same
//!     need);
//!   * `error.Closed` turned into a clean end-of-stream for consumers;
//!   * counters for diagnostics: posted, received, dropped, high water.
//!
//! Reference: `davidapp/rtcbook/Common/Base/DMsgQueue.*`. That implementation is a
//! global `name -> queue` registry with a static handler list and a fixed
//! 30-slot timer table. This port is an instance: it owns its storage, takes an
//! allocator, and introduces no process-wide mutable state. A worker thread is
//! just a function that calls `receive` in a loop.
//!
//! The upstream `DMsgQueue` is a process-wide `name -> queue` registry; this
//! module is an instance. Registered as `U-MSGQUEUE-GLOBAL` in
//! `doc/rtcbook/reference-defects.md`.

const std = @import("std");

pub const Stats = struct {
    /// Items accepted by `post` or `tryPost`.
    posted: usize = 0,
    /// Items handed to a consumer.
    received: usize = 0,
    /// `tryPost` calls rejected because the queue was full.
    dropped: usize = 0,
    /// Largest number of buffered items observed.
    high_water: usize = 0,
};

/// Creates a queue type for `T`. Each instance owns its ring buffer.
pub fn Queue(comptime T: type) type {
    return struct {
        const Self = @This();

        inner: std.Io.Queue(T),
        storage: []T,
        gpa: std.mem.Allocator,
        counters: Counters = .{},

        /// Accessors are atomic, but a snapshot is not synchronized with
        /// concurrent producers or consumers.
        const Counters = struct {
            posted: std.atomic.Value(usize) = .init(0),
            received: std.atomic.Value(usize) = .init(0),
            dropped: std.atomic.Value(usize) = .init(0),
            outstanding: std.atomic.Value(usize) = .init(0),
            high_water: std.atomic.Value(usize) = .init(0),
        };

        pub const Error = error{
            /// `tryPost` found no free slot.
            Full,
            /// The queue was closed; no further items can be posted.
            Closed,
            /// `init` was called with a zero capacity.
            InvalidCapacity,
        };

        /// Allocates room for `slots` items. `slots` must be at least 1.
        pub fn init(gpa: std.mem.Allocator, slots: usize) (error{InvalidCapacity} || std.mem.Allocator.Error)!Self {
            if (slots == 0) return error.InvalidCapacity;
            const storage = try gpa.alloc(T, slots);
            return .{
                .inner = .init(storage),
                .storage = storage,
                .gpa = gpa,
            };
        }

        /// Frees the ring buffer. All producers and consumers must have stopped.
        pub fn deinit(self: *Self) void {
            self.gpa.free(self.storage);
            self.* = undefined;
        }

        pub fn capacity(self: *const Self) usize {
            return self.storage.len;
        }

        /// Approximate number of buffered items.
        pub fn pending(self: *const Self) usize {
            return self.counters.outstanding.load(.monotonic);
        }

        /// Posts one item, blocking while the queue is full.
        pub fn post(self: *Self, io: std.Io, item: T) error{Closed}!void {
            self.beginPost();
            self.inner.putOneUncancelable(io, item) catch |err| {
                self.abortPost();
                return err;
            };
            _ = self.counters.posted.fetchAdd(1, .monotonic);
        }

        /// Posts one item only if a slot is free. Never blocks.
        pub fn tryPost(self: *Self, io: std.Io, item: T) error{ Full, Closed }!void {
            self.beginPost();
            const accepted = self.inner.putUncancelable(io, &.{item}, 0) catch |err| {
                self.abortPost();
                return err;
            };
            if (accepted == 1) {
                _ = self.counters.posted.fetchAdd(1, .monotonic);
                return;
            }
            self.abortPost();
            _ = self.counters.dropped.fetchAdd(1, .monotonic);
            return error.Full;
        }

        /// Blocks until an item is available. Returns null once the queue has
        /// been closed and all buffered items have been handed out.
        pub fn receive(self: *Self, io: std.Io) ?T {
            const item = self.inner.getOneUncancelable(io) catch return null;
            _ = self.counters.received.fetchAdd(1, .monotonic);
            _ = self.counters.outstanding.fetchSub(1, .monotonic);
            return item;
        }

        /// Receives without blocking. Returns null when the queue is empty or
        /// closed. Used by callers that need to inspect the head, such as a
        /// render queue that drops the oldest frame when it is full.
        pub fn tryReceive(self: *Self, io: std.Io) ?T {
            var buffer: [1]T = undefined;
            const count = self.inner.getUncancelable(io, &buffer, 0) catch return null;
            if (count == 0) return null;

            _ = self.counters.received.fetchAdd(1, .monotonic);
            _ = self.counters.outstanding.fetchSub(1, .monotonic);
            return buffer[0];
        }

        /// Wakes every blocked producer and consumer. Buffered items are still
        /// delivered before `receive` starts returning null.
        pub fn close(self: *Self, io: std.Io) void {
            self.inner.close(io);
        }

        pub fn stats(self: *const Self) Stats {
            return .{
                .posted = self.counters.posted.load(.monotonic),
                .received = self.counters.received.load(.monotonic),
                .dropped = self.counters.dropped.load(.monotonic),
                .high_water = self.counters.high_water.load(.monotonic),
            };
        }

        /// Counts an item as outstanding *before* it becomes visible, so a
        /// consumer cannot decrement the counter before the producer
        /// increments it. Otherwise `outstanding` wraps around.
        fn beginPost(self: *Self) void {
            const after = self.counters.outstanding.fetchAdd(1, .monotonic) + 1;
            // `outstanding` counts in-flight posts too, so it can briefly
            // exceed the ring size. The observable high water cannot.
            const observed = @min(after, self.storage.len);
            _ = self.counters.high_water.fetchMax(observed, .monotonic);
        }

        fn abortPost(self: *Self) void {
            _ = self.counters.outstanding.fetchSub(1, .monotonic);
        }
    };
}

/// A small struct message, useful for lessons and tests that do not want to
/// queue pointers.
pub const Message = struct {
    id: u32,
    payload: u64 = 0,
};

test "items are received in the order they were posted" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Q = Queue(u32);
    var queue = try Q.init(gpa, 4);
    defer queue.deinit();

    for ([_]u32{ 10, 20, 30, 40 }) |value| try queue.post(io, value);

    for ([_]u32{ 10, 20, 30, 40 }) |expected| {
        try std.testing.expectEqual(expected, queue.receive(io).?);
    }

    // An open, empty queue blocks; null only means "closed and drained".
    queue.close(io);
    try std.testing.expect(queue.receive(io) == null);
}

test "tryPost reports Full instead of blocking" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Q = Queue(u32);
    var queue = try Q.init(gpa, 2);
    defer queue.deinit();

    try queue.tryPost(io, 1);
    try queue.tryPost(io, 2);
    try std.testing.expectError(error.Full, queue.tryPost(io, 3));

    // A full `tryPost` must not consume the item.
    try std.testing.expectEqual(@as(u32, 1), queue.receive(io).?);
    try std.testing.expectEqual(@as(u32, 2), queue.receive(io).?);

    const stats = queue.stats();
    try std.testing.expectEqual(@as(usize, 2), stats.posted);
    try std.testing.expectEqual(@as(usize, 1), stats.dropped);
}

test "close drains buffered items and then reports end of stream" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Q = Queue(u32);
    var queue = try Q.init(gpa, 4);
    defer queue.deinit();

    try queue.post(io, 7);
    try queue.post(io, 8);
    queue.close(io);

    try std.testing.expectEqual(@as(u32, 7), queue.receive(io).?);
    try std.testing.expectEqual(@as(u32, 8), queue.receive(io).?);
    try std.testing.expect(queue.receive(io) == null);
    try std.testing.expect(queue.receive(io) == null);

    try std.testing.expectError(error.Closed, queue.post(io, 9));
    try std.testing.expectError(error.Closed, queue.tryPost(io, 9));
}

test "tryReceive is non-blocking and drains what is buffered" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Q = Queue(u32);
    var queue = try Q.init(gpa, 2);
    defer queue.deinit();

    // Empty: must return immediately rather than wait.
    try std.testing.expect(queue.tryReceive(io) == null);

    try queue.post(io, 7);
    try std.testing.expectEqual(@as(u32, 7), queue.tryReceive(io).?);
    try std.testing.expect(queue.tryReceive(io) == null);

    queue.close(io);
    try std.testing.expect(queue.tryReceive(io) == null);
}

test "zero capacity is rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidCapacity, Queue(u8).init(gpa, 0));
}

test "stats track high water and outstanding items" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Q = Queue(u32);
    var queue = try Q.init(gpa, 8);
    defer queue.deinit();

    for (0..5) |i| try queue.post(io, @intCast(i));
    try std.testing.expectEqual(@as(usize, 5), queue.pending());

    _ = queue.receive(io);
    _ = queue.receive(io);
    try std.testing.expectEqual(@as(usize, 3), queue.pending());

    for (0..4) |i| try queue.post(io, @intCast(i));

    const stats = queue.stats();
    try std.testing.expectEqual(@as(usize, 9), stats.posted);
    try std.testing.expectEqual(@as(usize, 2), stats.received);
    try std.testing.expectEqual(@as(usize, 7), stats.high_water);
}

test "capacity reports the ring size" {
    const gpa = std.testing.allocator;
    const Q = Queue(Message);
    var queue = try Q.init(gpa, 3);
    defer queue.deinit();
    try std.testing.expectEqual(@as(usize, 3), queue.capacity());
}

const ConcurrentContext = struct {
    q: *Queue(u32),
    io: std.Io,
    sum: u64 = 0,
    count: usize = 0,
};

fn produce(ctx: *ConcurrentContext, first: u32, count: u32) void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        ctx.q.post(ctx.io, first + i) catch return;
    }
}

fn consume(ctx: *ConcurrentContext) void {
    while (ctx.q.receive(ctx.io)) |value| {
        ctx.sum += value;
        ctx.count += 1;
    }
}

test "concurrent producers and consumers lose nothing" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Q = Queue(u32);
    // Small capacity so producers really block and wake.
    var queue = try Q.init(gpa, 8);
    defer queue.deinit();

    var producer_a: ConcurrentContext = .{ .q = &queue, .io = io };
    var producer_b: ConcurrentContext = .{ .q = &queue, .io = io };
    var consumer_a: ConcurrentContext = .{ .q = &queue, .io = io };
    var consumer_b: ConcurrentContext = .{ .q = &queue, .io = io };

    const thread_a = try std.Thread.spawn(.{}, produce, .{ &producer_a, @as(u32, 0), @as(u32, 200) });
    const thread_b = try std.Thread.spawn(.{}, produce, .{ &producer_b, @as(u32, 200), @as(u32, 200) });
    const thread_c = try std.Thread.spawn(.{}, consume, .{&consumer_a});
    const thread_d = try std.Thread.spawn(.{}, consume, .{&consumer_b});

    thread_a.join();
    thread_b.join();

    // Producers are done; close so the consumers can finish once drained.
    queue.close(io);
    thread_c.join();
    thread_d.join();

    try std.testing.expectEqual(@as(usize, 400), consumer_a.count + consumer_b.count);
    // 0 + 1 + ... + 399
    try std.testing.expectEqual(@as(u64, 79_800), consumer_a.sum + consumer_b.sum);

    const stats = queue.stats();
    try std.testing.expectEqual(@as(usize, 400), stats.posted);
    try std.testing.expectEqual(@as(usize, 400), stats.received);
    try std.testing.expectEqual(@as(usize, 0), stats.dropped);
    try std.testing.expectEqual(@as(usize, 0), queue.pending());
}
