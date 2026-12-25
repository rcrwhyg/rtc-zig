//! Reordering jitter buffer with an adaptive playout delay.
//!
//! Frames have a scheduled playout time derived from the first arrival, the
//! frame interval and the target delay. A frame that arrives after its slot is
//! late; a slot whose frame never arrives is a stall. Late arrivals raise the
//! target delay, and a long clean run lowers it again, which is the trade-off
//! a receiver makes between latency and playback gaps.

const std = @import("std");

pub const Frame = struct {
    sequence: u32,
    payload: []u8,

    pub fn deinit(self: *Frame, gpa: std.mem.Allocator) void {
        gpa.free(self.payload);
        self.* = undefined;
    }
};

pub const Stats = struct {
    received: usize = 0,
    delivered: usize = 0,
    late: usize = 0,
    duplicates: usize = 0,
    lost: usize = 0,
    stalls: usize = 0,
    max_wait_ms: f64 = 0,
};

const Entry = struct {
    sequence: u32,
    arrival_ms: f64,
    payload: []u8,
};

pub const Buffer = struct {
    gpa: std.mem.Allocator,
    next_sequence: u32,
    first_sequence: u32,
    frame_interval_ms: f64,
    target_delay_ms: f64,
    min_delay_ms: f64 = 20,
    max_delay_ms: f64 = 400,
    capacity: usize = 500,
    /// When false the target delay never changes (a fixed buffer).
    adaptive: bool = true,
    base_arrival_ms: f64 = 0,
    base_set: bool = false,
    entries: std.ArrayList(Entry),
    stats: Stats = .{},
    delivered_since_adjust: usize = 0,

    pub fn init(
        gpa: std.mem.Allocator,
        first_sequence: u32,
        initial_delay_ms: f64,
        frame_interval_ms: f64,
    ) Buffer {
        return .{
            .gpa = gpa,
            .next_sequence = first_sequence,
            .first_sequence = first_sequence,
            .frame_interval_ms = frame_interval_ms,
            .target_delay_ms = initial_delay_ms,
            .entries = .empty,
        };
    }

    pub fn deinit(self: *Buffer) void {
        for (self.entries.items) |entry| self.gpa.free(entry.payload);
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn setTargetDelay(self: *Buffer, delay_ms: f64) void {
        self.target_delay_ms = std.math.clamp(delay_ms, self.min_delay_ms, self.max_delay_ms);
    }

    /// When `sequence` should be played, given the current target delay.
    pub fn scheduledTime(self: *const Buffer, sequence: u32) f64 {
        const offset = sequence -% self.first_sequence;
        return self.base_arrival_ms + self.target_delay_ms +
            @as(f64, @floatFromInt(offset)) * self.frame_interval_ms;
    }

    pub fn insert(self: *Buffer, sequence: u32, arrival_ms: f64, payload: []const u8) !void {
        self.stats.received += 1;

        // Track the minimum arrival offset, which estimates the network's
        // baseline delay. Using the first arrival instead would let that
        // frame's jitter shift every later slot.
        const offset = sequence -% self.first_sequence;
        const offset_ms = arrival_ms - @as(f64, @floatFromInt(offset)) * self.frame_interval_ms;
        if (!self.base_set or offset_ms < self.base_arrival_ms) {
            self.base_arrival_ms = offset_ms;
            self.base_set = true;
        }

        if (sequence < self.next_sequence) {
            self.stats.late += 1;
            self.adaptUp();
            return;
        }

        for (self.entries.items) |entry| {
            if (entry.sequence == sequence) {
                self.stats.duplicates += 1;
                return;
            }
        }

        // Arriving after the slot still lets the frame be delivered, but it is
        // reported as late and stretches the target delay.
        if (arrival_ms > self.scheduledTime(sequence)) {
            self.stats.late += 1;
            self.adaptUp();
        }

        const copy = try self.gpa.dupe(u8, payload);
        errdefer self.gpa.free(copy);

        try self.entries.append(self.gpa, .{
            .sequence = sequence,
            .arrival_ms = arrival_ms,
            .payload = copy,
        });

        var index = self.entries.items.len - 1;
        while (index > 0 and self.entries.items[index - 1].sequence > sequence) : (index -= 1) {
            self.entries.items[index] = self.entries.items[index - 1];
        }
        self.entries.items[index] = .{
            .sequence = sequence,
            .arrival_ms = arrival_ms,
            .payload = copy,
        };

        if (self.entries.items.len > self.capacity) {
            const dropped = self.entries.orderedRemove(0);
            self.gpa.free(dropped.payload);
            self.stats.lost += 1;
            self.next_sequence = @max(self.next_sequence, dropped.sequence + 1);
        }
    }

    /// Returns the frame for the current slot, or null if the slot is in the
    /// future. Missing slots are counted as stalls and skipped.
    pub fn pop(self: *Buffer, now_ms: f64) ?Frame {
        if (!self.base_set) {
            return null;
        }

        while (true) {
            if (now_ms < self.scheduledTime(self.next_sequence)) {
                return null;
            }

            var found: ?usize = null;
            for (self.entries.items, 0..) |entry, index| {
                if (entry.sequence == self.next_sequence) {
                    found = index;
                    break;
                }
            }

            const index = found orelse {
                // The slot passed with no frame: a playback gap.
                self.stats.stalls += 1;
                self.stats.lost += 1;
                self.next_sequence +%= 1;
                continue;
            };

            const entry = self.entries.orderedRemove(index);
            self.next_sequence +%= 1;
            self.stats.delivered += 1;
            self.stats.max_wait_ms = @max(self.stats.max_wait_ms, now_ms - entry.arrival_ms);
            self.delivered_since_adjust += 1;
            if (self.adaptive and self.delivered_since_adjust >= 200) {
                self.delivered_since_adjust = 0;
                self.target_delay_ms = @max(self.min_delay_ms, self.target_delay_ms - 5);
            }
            return .{ .sequence = entry.sequence, .payload = entry.payload };
        }
    }

    fn adaptUp(self: *Buffer) void {
        if (!self.adaptive) return;
        self.target_delay_ms = @min(self.max_delay_ms, self.target_delay_ms + 10);
        self.delivered_since_adjust = 0;
    }
};

test "frames play on their scheduled slots" {
    const gpa = std.testing.allocator;
    var buffer = Buffer.init(gpa, 0, 20, 20);
    defer buffer.deinit();

    try buffer.insert(0, 0, "a");
    try buffer.insert(1, 20, "b");
    try buffer.insert(2, 40, "c");

    try std.testing.expect(buffer.pop(19) == null);

    var frame = buffer.pop(20).?;
    defer frame.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), frame.sequence);
    try std.testing.expectEqualStrings("a", frame.payload);

    var second = buffer.pop(40).?;
    defer second.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), second.sequence);

    var third = buffer.pop(60).?;
    defer third.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), third.sequence);
}

test "a slot with no frame is a stall and is skipped" {
    const gpa = std.testing.allocator;
    var buffer = Buffer.init(gpa, 0, 20, 20);
    defer buffer.deinit();

    try buffer.insert(0, 0, "a");
    try buffer.insert(2, 40, "c");

    var first = buffer.pop(20).?;
    defer first.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), first.sequence);

    // Slot 1 is due at 40 ms and empty.
    try std.testing.expect(buffer.pop(40) == null);
    try std.testing.expectEqual(@as(usize, 1), buffer.stats.lost);
    try std.testing.expectEqual(@as(usize, 1), buffer.stats.stalls);

    var third = buffer.pop(60).?;
    defer third.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), third.sequence);
}

test "late arrivals and duplicates are counted, and lateness raises the delay" {
    const gpa = std.testing.allocator;
    var buffer = Buffer.init(gpa, 0, 20, 20);
    defer buffer.deinit();

    try buffer.insert(0, 0, "a");
    var first = buffer.pop(20).?;
    defer first.deinit(gpa);

    try buffer.insert(0, 30, "late");
    try std.testing.expectEqual(@as(usize, 1), buffer.stats.late);
    try std.testing.expectEqual(@as(f64, 30), buffer.target_delay_ms);

    // Slot 1 is now due at 50 ms, so an arrival at 40 ms is on time.
    try buffer.insert(1, 40, "b");
    try std.testing.expectEqual(@as(usize, 1), buffer.stats.late);

    try buffer.insert(1, 45, "b-again");
    try std.testing.expectEqual(@as(usize, 1), buffer.stats.duplicates);
    try std.testing.expectEqual(@as(usize, 1), buffer.entries.items.len);
}

test "arriving after the slot is reported late" {
    const gpa = std.testing.allocator;
    var buffer = Buffer.init(gpa, 0, 20, 20);
    defer buffer.deinit();

    try buffer.insert(0, 0, "a");
    try buffer.insert(1, 50, "b"); // slot 1 is due at 40 ms
    try std.testing.expectEqual(@as(usize, 1), buffer.stats.late);
    try std.testing.expectEqual(@as(f64, 30), buffer.target_delay_ms);
}
