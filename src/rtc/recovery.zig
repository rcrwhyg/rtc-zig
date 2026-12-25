//! Packet recovery building blocks: a NACK retransmission cache and XOR FEC.
//!
//! Both are intentionally small. The NACK cache keeps the most recent packets
//! so a receiver's feedback can be answered without re-encoding. XOR FEC adds
//! one parity packet per block, which recovers a single loss without a round
//! trip. The trade-off between latency, overhead and residual loss is measured
//! in `ch08/03_recovery`.

const std = @import("std");

pub const Error = error{
    InvalidLength,
    InvalidBlock,
    TooLarge,
} || std.mem.Allocator.Error;

pub const NackCache = struct {
    gpa: std.mem.Allocator,
    capacity: usize,
    entries: std.ArrayList(Entry),

    const Entry = struct {
        sequence: u16,
        payload: []u8,
    };

    pub fn init(gpa: std.mem.Allocator, capacity: usize) NackCache {
        return .{ .gpa = gpa, .capacity = @max(capacity, 1), .entries = .empty };
    }

    pub fn deinit(self: *NackCache) void {
        for (self.entries.items) |entry| self.gpa.free(entry.payload);
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn insert(self: *NackCache, sequence: u16, payload: []const u8) Error!void {
        if (self.lookup(sequence) != null) return;

        const copy = try self.gpa.dupe(u8, payload);
        errdefer self.gpa.free(copy);
        try self.entries.append(self.gpa, .{ .sequence = sequence, .payload = copy });

        if (self.entries.items.len > self.capacity) {
            const dropped = self.entries.orderedRemove(0);
            self.gpa.free(dropped.payload);
        }
    }

    pub fn lookup(self: *const NackCache, sequence: u16) ?[]const u8 {
        for (self.entries.items) |entry| {
            if (entry.sequence == sequence) return entry.payload;
        }
        return null;
    }

    pub fn len(self: *const NackCache) usize {
        return self.entries.items.len;
    }
};

pub const XorFec = struct {
    /// XORs equally sized packets together.
    pub fn parity(gpa: std.mem.Allocator, packets: []const []const u8) Error![]u8 {
        if (packets.len == 0) return error.InvalidBlock;
        const length = packets[0].len;
        if (length == 0) return error.InvalidLength;

        const parity_bytes = try gpa.alloc(u8, length);
        @memset(parity_bytes, 0);
        for (packets) |packet| {
            if (packet.len != length) {
                gpa.free(parity_bytes);
                return error.InvalidLength;
            }
            for (parity_bytes, packet) |*dest, byte| dest.* ^= byte;
        }
        return parity_bytes;
    }

    /// Reconstructs the single missing packet of a block.
    pub fn recover(
        received: []const ?[]const u8,
        parity_bytes: []const u8,
        out: []u8,
    ) Error!void {
        if (out.len != parity_bytes.len) return error.InvalidLength;

        var missing: ?usize = null;
        for (received, 0..) |packet, index| {
            if (packet) |bytes| {
                if (bytes.len != parity_bytes.len) return error.InvalidLength;
            } else if (missing == null) {
                missing = index;
            } else {
                return error.InvalidBlock;
            }
        }
        if (missing == null) return error.InvalidBlock;

        @memcpy(out, parity_bytes);
        for (received) |packet| {
            if (packet) |bytes| {
                for (out, bytes) |*dest, byte| dest.* ^= byte;
            }
        }
    }
};

test "NACK cache is bounded and returns stored packets" {
    const gpa = std.testing.allocator;
    var cache = NackCache.init(gpa, 3);
    defer cache.deinit();

    try cache.insert(1, "one");
    try cache.insert(2, "two");
    try cache.insert(3, "three");
    try std.testing.expectEqualStrings("two", cache.lookup(2).?);

    try cache.insert(4, "four");
    try std.testing.expectEqual(@as(usize, 3), cache.len());
    try std.testing.expect(cache.lookup(1) == null);
    try std.testing.expectEqualStrings("four", cache.lookup(4).?);

    try cache.insert(4, "four again");
    try std.testing.expectEqualStrings("four", cache.lookup(4).?);
}

test "XOR FEC recovers exactly one loss per block" {
    const gpa = std.testing.allocator;
    const packets = [_][]const u8{
        "aaaa",
        "bbbb",
        "cccc",
        "dddd",
    };
    const parity_bytes = try XorFec.parity(gpa, &packets);
    defer gpa.free(parity_bytes);

    var received = [_]?[]const u8{ packets[0], null, packets[2], packets[3] };
    var recovered: [4]u8 = undefined;
    try XorFec.recover(&received, parity_bytes, &recovered);
    try std.testing.expectEqualStrings("bbbb", &recovered);

    // Two losses cannot be recovered from one parity packet.
    received[1] = packets[1];
    received[2] = null;
    received[3] = null;
    try std.testing.expectError(error.InvalidBlock, XorFec.recover(&received, parity_bytes, &recovered));
}

test "XOR FEC rejects unequal packet sizes" {
    const gpa = std.testing.allocator;
    const packets = [_][]const u8{ "aa", "bbb" };
    try std.testing.expectError(error.InvalidLength, XorFec.parity(gpa, &packets));
}
