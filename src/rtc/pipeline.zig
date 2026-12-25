//! Bounded channels for pipeline stages.
//!
//! A stage writes into a channel and the next stage drains it. The channel is
//! deliberately synchronous: `push` never blocks, so the caller decides how to
//! react when a stage is full. That makes backpressure explicit and keeps the
//! pipeline testable without threads.

const std = @import("std");

pub const Policy = enum {
    /// Reject the new item and let the caller retry (backpressure).
    block,
    /// Drop the oldest queued item to make room.
    drop_oldest,
    /// Drop the new item.
    drop_newest,
};

pub const Stats = struct {
    accepted: usize = 0,
    dropped: usize = 0,
    peak_pending: usize = 0,
};

pub fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        buffer: []T,
        head: usize = 0,
        length: usize = 0,
        policy: Policy,
        counters: Stats = .{},

        pub fn init(gpa: std.mem.Allocator, slots: usize, policy: Policy) !Self {
            if (slots == 0) return error.InvalidCapacity;
            return .{
                .gpa = gpa,
                .buffer = try gpa.alloc(T, slots),
                .policy = policy,
            };
        }

        pub fn deinit(self: *Self) void {
            self.gpa.free(self.buffer);
            self.* = undefined;
        }

        pub fn capacity(self: *const Self) usize {
            return self.buffer.len;
        }

        pub fn pending(self: *const Self) usize {
            return self.length;
        }

        pub fn isFull(self: *const Self) bool {
            return self.length == self.buffer.len;
        }

        /// Returns true when `item` was stored. For `drop_oldest` the oldest
        /// item is discarded and the new one is stored.
        pub fn push(self: *Self, item: T) bool {
            if (self.isFull()) {
                switch (self.policy) {
                    .block => return false,
                    .drop_newest => {
                        self.counters.dropped += 1;
                        return false;
                    },
                    .drop_oldest => {
                        _ = self.pop();
                        self.counters.dropped += 1;
                    },
                }
            }

            const index = (self.head + self.length) % self.buffer.len;
            self.buffer[index] = item;
            self.length += 1;
            self.counters.accepted += 1;
            self.counters.peak_pending = @max(self.counters.peak_pending, self.length);
            return true;
        }

        pub fn pop(self: *Self) ?T {
            if (self.length == 0) return null;
            const item = self.buffer[self.head];
            self.head = (self.head + 1) % self.buffer.len;
            self.length -= 1;
            return item;
        }

        pub fn stats(self: *const Self) Stats {
            return self.counters;
        }
    };
}

test "channel preserves FIFO order across wraparound" {
    const gpa = std.testing.allocator;
    var channel = try Channel(u32).init(gpa, 3, .block);
    defer channel.deinit();

    try std.testing.expect(channel.push(1));
    try std.testing.expect(channel.push(2));
    try std.testing.expect(channel.push(3));
    try std.testing.expect(!channel.push(4)); // full, no drop

    try std.testing.expectEqual(@as(?u32, 1), channel.pop());
    try std.testing.expect(channel.push(4));
    try std.testing.expectEqual(@as(?u32, 2), channel.pop());
    try std.testing.expectEqual(@as(?u32, 3), channel.pop());
    try std.testing.expectEqual(@as(?u32, 4), channel.pop());
    try std.testing.expect(channel.pop() == null);

    try std.testing.expectEqual(@as(usize, 4), channel.stats().accepted);
    try std.testing.expectEqual(@as(usize, 0), channel.stats().dropped);
}

test "drop policies differ when the channel is full" {
    const gpa = std.testing.allocator;

    var oldest = try Channel(u32).init(gpa, 2, .drop_oldest);
    defer oldest.deinit();
    _ = oldest.push(1);
    _ = oldest.push(2);
    try std.testing.expect(oldest.push(3));
    try std.testing.expectEqual(@as(?u32, 2), oldest.pop());
    try std.testing.expectEqual(@as(?u32, 3), oldest.pop());
    try std.testing.expectEqual(@as(usize, 1), oldest.stats().dropped);

    var newest = try Channel(u32).init(gpa, 2, .drop_newest);
    defer newest.deinit();
    _ = newest.push(1);
    _ = newest.push(2);
    try std.testing.expect(!newest.push(3));
    try std.testing.expectEqual(@as(?u32, 1), newest.pop());
    try std.testing.expectEqual(@as(?u32, 2), newest.pop());
    try std.testing.expectEqual(@as(usize, 1), newest.stats().dropped);
}
