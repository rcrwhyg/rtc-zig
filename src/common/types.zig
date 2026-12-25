//! Basic type aliases and bit helpers.
//!
//! Mirrors the intent of `Common/DTypes.h` from the C++ reference project, but
//! uses Zig's native integer types directly instead of typedefs. The aliases
//! below exist only where a domain name is clearer than a raw integer type.

const std = @import("std");

/// One byte in a network packet or media buffer.
pub const Byte = u8;

/// Opaque client identifier used by the HelloRTC protocol.
pub const UserId = u32;

/// Sequence number used by RTP/RTCP-style protocols.
pub const SequenceNumber = u16;

/// Duration in milliseconds.
pub const Millis = i64;

/// Socket handle type of the current platform.
pub const SocketHandle = std.Io.net.Socket.Handle;

/// Largest value representable by the given integer type.
pub fn maxOf(comptime T: type) T {
    return std.math.maxInt(T);
}

/// Clamp `value` into the inclusive range `[low, high]`.
pub fn clamp(comptime T: type, value: T, low: T, high: T) T {
    std.debug.assert(low <= high);
    return @min(@max(value, low), high);
}

/// `D_MAKE_UINT16(a, b)` from the reference code: `a` is the low byte.
pub inline fn makeU16(low: u8, high: u8) u16 {
    return @as(u16, low) | (@as(u16, high) << 8);
}

/// `D_MAKE_UINT32(a, b)`: `low` is the low 16 bits.
pub inline fn makeU32(low: u16, high: u16) u32 {
    return @as(u32, low) | (@as(u32, high) << 16);
}

pub inline fn lowByte(value: u32) u8 {
    return @truncate(value);
}

pub inline fn highByte(value: u32) u8 {
    return @truncate(value >> 8);
}

pub inline fn lowWord(value: u32) u16 {
    return @truncate(value);
}

pub inline fn highWord(value: u32) u16 {
    return @truncate(value >> 16);
}

/// `D_AVG(a, b)`: rounded-up average without floating point.
pub inline fn average(a: u16, b: u16) u16 {
    return (a + b + 1) >> 1;
}

test "makeU16 and makeU32 compose bytes in little-endian order" {
    try std.testing.expectEqual(@as(u16, 0x0201), makeU16(0x01, 0x02));
    try std.testing.expectEqual(@as(u32, 0x04030201), makeU32(makeU16(0x01, 0x02), makeU16(0x03, 0x04)));
}

test "word and byte extraction" {
    const value: u32 = 0x12345678;
    try std.testing.expectEqual(@as(u8, 0x78), lowByte(value));
    try std.testing.expectEqual(@as(u8, 0x56), highByte(value));
    try std.testing.expectEqual(@as(u16, 0x5678), lowWord(value));
    try std.testing.expectEqual(@as(u16, 0x1234), highWord(value));
}

test "clamp and average" {
    try std.testing.expectEqual(@as(i32, 10), clamp(i32, 42, 0, 10));
    try std.testing.expectEqual(@as(i32, 0), clamp(i32, -1, 0, 10));
    try std.testing.expectEqual(@as(u16, 3), average(2, 3));
}
