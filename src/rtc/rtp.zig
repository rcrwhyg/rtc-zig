//! RTP packet header parsing and serialization (RFC 3550).
//!
//! The model covers the fixed header, CSRC list, one header extension and the
//! payload. Padding is stripped on parse and reported; serialization does not
//! add padding. RTCP is in `rtcp.zig`.

const std = @import("std");

pub const Error = error{
    Truncated,
    InvalidVersion,
    InvalidHeader,
    TooLarge,
} || std.mem.Allocator.Error;

pub const Header = struct {
    extension: bool = false,
    marker: bool = false,
    payload_type: u8 = 96,
    sequence: u16 = 0,
    timestamp: u32 = 0,
    ssrc: u32 = 0,
    csrc: []const u32 = &.{},
    extension_profile: u16 = 0,
    extension_data: []const u8 = &.{},
};

pub const Packet = struct {
    padding: bool,
    extension: bool,
    marker: bool,
    payload_type: u8,
    sequence: u16,
    timestamp: u32,
    ssrc: u32,
    csrc: []u32,
    extension_profile: ?u16,
    extension_data: []const u8,
    payload: []const u8,
    padding_len: u8,

    pub fn deinit(self: *Packet, gpa: std.mem.Allocator) void {
        gpa.free(self.csrc);
        self.* = undefined;
    }
};

fn readU16(data: []const u8, offset: usize) Error!u16 {
    if (offset + 2 > data.len) return error.Truncated;
    return std.mem.readInt(u16, data[offset..][0..2], .big);
}

fn readU32(data: []const u8, offset: usize) Error!u32 {
    if (offset + 4 > data.len) return error.Truncated;
    return std.mem.readInt(u32, data[offset..][0..4], .big);
}

pub fn parse(gpa: std.mem.Allocator, data: []const u8) Error!Packet {
    if (data.len < 12) return error.Truncated;

    const version = data[0] >> 6;
    if (version != 2) return error.InvalidVersion;

    const padding = (data[0] & 0x20) != 0;
    const extension = (data[0] & 0x10) != 0;
    const csrc_count: usize = data[0] & 0x0F;
    const marker = (data[1] & 0x80) != 0;
    const payload_type = data[1] & 0x7F;

    var offset: usize = 12;
    if (offset + csrc_count * 4 > data.len) return error.Truncated;

    const csrc = try gpa.alloc(u32, csrc_count);
    errdefer gpa.free(csrc);
    var index: usize = 0;
    while (index < csrc_count) : (index += 1) {
        csrc[index] = try readU32(data, offset);
        offset += 4;
    }

    var extension_profile: ?u16 = null;
    var extension_data: []const u8 = &.{};
    if (extension) {
        if (offset + 4 > data.len) return error.Truncated;
        extension_profile = try readU16(data, offset);
        const words = try readU16(data, offset + 2);
        const bytes = @as(usize, words) * 4;
        offset += 4;
        if (offset + bytes > data.len) return error.Truncated;
        extension_data = data[offset..][0..bytes];
        offset += bytes;
    }

    if (offset > data.len) return error.Truncated;
    var payload = data[offset..];
    var padding_len: u8 = 0;
    if (padding) {
        if (payload.len == 0) return error.InvalidHeader;
        padding_len = payload[payload.len - 1];
        if (padding_len == 0 or padding_len > payload.len) return error.InvalidHeader;
        payload = payload[0 .. payload.len - padding_len];
    }

    return .{
        .padding = padding,
        .extension = extension,
        .marker = marker,
        .payload_type = payload_type,
        .sequence = try readU16(data, 2),
        .timestamp = try readU32(data, 4),
        .ssrc = try readU32(data, 8),
        .csrc = csrc,
        .extension_profile = extension_profile,
        .extension_data = extension_data,
        .payload = payload,
        .padding_len = padding_len,
    };
}

pub fn build(gpa: std.mem.Allocator, header: Header, payload: []const u8) Error![]u8 {
    if (header.csrc.len > 15) return error.InvalidHeader;
    if (header.payload_type > 127) return error.InvalidHeader;

    var extension_bytes: usize = 0;
    if (header.extension) {
        if (header.extension_data.len > 0x3FFF * 4) return error.TooLarge;
        extension_bytes = 4 + ((header.extension_data.len + 3) & ~@as(usize, 3));
    }

    const total = 12 + header.csrc.len * 4 + extension_bytes + payload.len;

    const message = try gpa.alloc(u8, total);
    errdefer gpa.free(message);

    message[0] = 0x80 |
        (if (header.extension) @as(u8, 0x10) else 0) |
        @as(u8, @intCast(header.csrc.len));
    message[1] = (if (header.marker) @as(u8, 0x80) else 0) | header.payload_type;

    std.mem.writeInt(u16, message[2..4], header.sequence, .big);
    std.mem.writeInt(u32, message[4..8], header.timestamp, .big);
    std.mem.writeInt(u32, message[8..12], header.ssrc, .big);

    var offset: usize = 12;
    for (header.csrc) |csrc| {
        std.mem.writeInt(u32, message[offset..][0..4], csrc, .big);
        offset += 4;
    }

    if (header.extension) {
        std.mem.writeInt(u16, message[offset..][0..2], header.extension_profile, .big);
        const words: u16 = @intCast((header.extension_data.len + 3) / 4);
        std.mem.writeInt(u16, message[offset + 2 ..][0..2], words, .big);
        offset += 4;
        @memcpy(message[offset..][0..header.extension_data.len], header.extension_data);
        const padding = ((header.extension_data.len + 3) & ~@as(usize, 3)) - header.extension_data.len;
        @memset(message[offset + header.extension_data.len ..][0..padding], 0);
        offset += ((header.extension_data.len + 3) & ~@as(usize, 3));
    }

    @memcpy(message[offset..][0..payload.len], payload);
    return message;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "parses a fixed header" {
    const gpa = std.testing.allocator;
    const data = [_]u8{
        0x80, 0x60, 0x12, 0x34,
        0x00, 0x00, 0x00, 0x01,
        0x00, 0x00, 0x00, 0x02,
    };

    var packet = try parse(gpa, &data);
    defer packet.deinit(gpa);

    try std.testing.expect(!packet.padding);
    try std.testing.expect(!packet.extension);
    try std.testing.expect(!packet.marker);
    try std.testing.expectEqual(@as(u8, 96), packet.payload_type);
    try std.testing.expectEqual(@as(u16, 0x1234), packet.sequence);
    try std.testing.expectEqual(@as(u32, 1), packet.timestamp);
    try std.testing.expectEqual(@as(u32, 2), packet.ssrc);
    try std.testing.expectEqual(@as(usize, 0), packet.csrc.len);
    try std.testing.expectEqual(@as(usize, 0), packet.payload.len);
}

test "round trips CSRC, extension and payload" {
    const gpa = std.testing.allocator;
    const csrc = [_]u32{ 0x1111_2222, 0x3333_4444 };
    const extension = [_]u8{ 1, 2, 3, 4, 5 };
    const payload = "opus frame";
    const header = Header{
        .marker = true,
        .payload_type = 111,
        .sequence = 42,
        .timestamp = 90_000,
        .ssrc = 0xdead_beef,
        .csrc = &csrc,
        .extension = true,
        .extension_profile = 0xBEDE,
        .extension_data = &extension,
    };

    const message = try build(gpa, header, payload);
    defer gpa.free(message);

    var packet = try parse(gpa, message);
    defer packet.deinit(gpa);

    try std.testing.expect(packet.marker);
    try std.testing.expectEqual(@as(u8, 111), packet.payload_type);
    try std.testing.expectEqual(@as(u16, 42), packet.sequence);
    try std.testing.expectEqual(@as(u32, 90_000), packet.timestamp);
    try std.testing.expectEqual(@as(u32, 0xdead_beef), packet.ssrc);
    try std.testing.expectEqualSlices(u32, &csrc, packet.csrc);
    try std.testing.expectEqual(@as(?u16, 0xBEDE), packet.extension_profile);
    try std.testing.expectEqualSlices(u8, &extension, packet.extension_data[0..extension.len]);
    try std.testing.expectEqualStrings(payload, packet.payload);
}

test "strips padding and rejects bad input" {
    const gpa = std.testing.allocator;
    const padded = [_]u8{
        0xA0, 0x60, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x09, 'a',  'b',  0x00, 0x02,
    };

    var packet = try parse(gpa, &padded);
    defer packet.deinit(gpa);
    try std.testing.expect(packet.padding);
    try std.testing.expectEqual(@as(u8, 2), packet.padding_len);
    try std.testing.expectEqualStrings("ab", packet.payload);

    try std.testing.expectError(error.Truncated, parse(gpa, padded[0..8]));
    const bad_version = [_]u8{ 0x40, 0x60, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.InvalidVersion, parse(gpa, &bad_version));
}
