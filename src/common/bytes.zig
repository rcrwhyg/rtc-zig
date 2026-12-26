//! Length-agnostic byte readers and writers.
//!
//! Zig's standard library already provides `std.base64`, `std.fmt.hexToBytes`
//! and `std.unicode`, so this module only covers what the lessons actually need
//! repeatedly: explicit-endian integer fields and length-prefixed payloads.
//!
//! This is the Zig counterpart of `DGrowBuffer` / `DReadBuffer` from
//! `Common/Base/DBuffer.h`. Unlike the C++ version, the writer owns an
//! `std.ArrayList(u8)` and is always bound to an explicit allocator. The C++
//! reader only asserts bounds and reads out of range in release builds; this
//! reader returns `error.Truncated` (`U-READBUFFER-BOUNDS` in
//! `doc/rtcbook/reference-defects.md`).

const std = @import("std");

/// Endianness of a wire field. `std.lang.Endian` is the 0.17 spelling;
/// `std.builtin.Endian` is kept as a deprecated alias.
pub const Endian = std.lang.Endian;

pub const ReadError = error{Truncated};

/// Appends fields to an owned byte buffer.
pub const Writer = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,
    endian: Endian = .big,

    pub fn init(gpa: std.mem.Allocator, endian: Endian) Writer {
        return .{ .gpa = gpa, .endian = endian };
    }

    pub fn deinit(self: *Writer) void {
        self.list.deinit(self.gpa);
    }

    pub fn len(self: *const Writer) usize {
        return self.list.items.len;
    }

    /// Borrows the accumulated bytes. The slice is invalidated by the next
    /// mutating write or by `finish`.
    pub fn bytes(self: *const Writer) []const u8 {
        return self.list.items;
    }

    pub fn writeU8(self: *Writer, value: u8) !void {
        try self.list.append(self.gpa, value);
    }

    pub fn writeU16(self: *Writer, value: u16) !void {
        return self.writeU16With(value, self.endian);
    }

    pub fn writeU32(self: *Writer, value: u32) !void {
        return self.writeU32With(value, self.endian);
    }

    pub fn writeU64(self: *Writer, value: u64) !void {
        return self.writeU64With(value, self.endian);
    }

    pub fn writeI32(self: *Writer, value: i32) !void {
        return self.writeI32With(value, self.endian);
    }

    pub fn writeU16With(self: *Writer, value: u16, endian: Endian) !void {
        return self.writeIntValue(u16, value, endian);
    }

    pub fn writeU32With(self: *Writer, value: u32, endian: Endian) !void {
        return self.writeIntValue(u32, value, endian);
    }

    pub fn writeU64With(self: *Writer, value: u64, endian: Endian) !void {
        return self.writeIntValue(u64, value, endian);
    }

    pub fn writeI32With(self: *Writer, value: i32, endian: Endian) !void {
        return self.writeIntValue(i32, value, endian);
    }

    pub fn writeBytes(self: *Writer, value: []const u8) !void {
        try self.list.appendSlice(self.gpa, value);
    }

    /// Writes `len` as a `u16` using the writer's endianness, then the bytes.
    pub fn writeStringU16(self: *Writer, value: []const u8) !void {
        if (value.len > std.math.maxInt(u16)) return error.StringTooLong;
        try self.writeU16(@intCast(value.len));
        try self.writeBytes(value);
    }

    /// Writes `len` as a `u32` using the writer's endianness, then the bytes.
    pub fn writeStringU32(self: *Writer, value: []const u8) !void {
        if (value.len > std.math.maxInt(u32)) return error.StringTooLong;
        try self.writeU32(@intCast(value.len));
        try self.writeBytes(value);
    }

    /// Transfers ownership of the accumulated bytes to the caller and leaves
    /// the writer empty. On success it may be reused or safely deinitialized.
    pub fn finish(self: *Writer) ![]u8 {
        return self.list.toOwnedSlice(self.gpa);
    }

    fn writeIntValue(self: *Writer, comptime T: type, value: T, endian: Endian) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, value, endian);
        try self.list.appendSlice(self.gpa, &tmp);
    }
};

/// Reads fields from a borrowed byte slice. The reader never allocates.
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,
    endian: Endian = .big,

    pub fn init(buf: []const u8, endian: Endian) Reader {
        return .{ .buf = buf, .endian = endian };
    }

    pub fn remaining(self: *const Reader) usize {
        return self.buf.len - self.pos;
    }

    pub fn atEnd(self: *const Reader) bool {
        return self.pos == self.buf.len;
    }

    pub fn readU8(self: *Reader) ReadError!u8 {
        try self.ensure(1);
        const value = self.buf[self.pos];
        self.pos += 1;
        return value;
    }

    pub fn readU16(self: *Reader) ReadError!u16 {
        return self.readU16With(self.endian);
    }

    pub fn readU32(self: *Reader) ReadError!u32 {
        return self.readU32With(self.endian);
    }

    pub fn readU64(self: *Reader) ReadError!u64 {
        return self.readU64With(self.endian);
    }

    pub fn readI32(self: *Reader) ReadError!i32 {
        return self.readI32With(self.endian);
    }

    pub fn readU16With(self: *Reader, endian: Endian) ReadError!u16 {
        return self.readIntValue(u16, endian);
    }

    pub fn readU32With(self: *Reader, endian: Endian) ReadError!u32 {
        return self.readIntValue(u32, endian);
    }

    pub fn readU64With(self: *Reader, endian: Endian) ReadError!u64 {
        return self.readIntValue(u64, endian);
    }

    pub fn readI32With(self: *Reader, endian: Endian) ReadError!i32 {
        return self.readIntValue(i32, endian);
    }

    /// Returns a borrowed slice of exactly `count` bytes.
    pub fn readSlice(self: *Reader, count: usize) ReadError![]const u8 {
        try self.ensure(count);
        const value = self.buf[self.pos..][0..count];
        self.pos += count;
        return value;
    }

    /// Returns the rest of the input and advances to the end.
    pub fn readRemaining(self: *Reader) []const u8 {
        const value = self.buf[self.pos..];
        self.pos = self.buf.len;
        return value;
    }

    pub fn readStringU16(self: *Reader) ReadError![]const u8 {
        const count = try self.readU16();
        return self.readSlice(count);
    }

    pub fn readStringU32(self: *Reader) ReadError![]const u8 {
        const count = try self.readU32();
        return self.readSlice(count);
    }

    fn ensure(self: *const Reader, count: usize) ReadError!void {
        if (count > self.buf.len - self.pos) return error.Truncated;
    }

    fn readIntValue(self: *Reader, comptime T: type, endian: Endian) ReadError!T {
        const count = @sizeOf(T);
        try self.ensure(count);
        const ptr: *const [count]u8 = @ptrCast(self.buf[self.pos..].ptr);
        const value = std.mem.readInt(T, ptr, endian);
        self.pos += count;
        return value;
    }
};

test "big-endian round trip" {
    const gpa = std.testing.allocator;
    var writer = Writer.init(gpa, .big);
    defer writer.deinit();

    try writer.writeU8(0x7f);
    try writer.writeU16(0x1234);
    try writer.writeU32(0x89abcdef);
    try writer.writeU64(0x0123456789abcdef);
    try writer.writeStringU16("hello");
    try writer.writeStringU32("rtc");

    const encoded = try writer.finish();
    defer gpa.free(encoded);

    try std.testing.expectEqualSlices(u8, &.{
        0x7f,
        0x12,
        0x34,
        0x89,
        0xab,
        0xcd,
        0xef,
        0x01,
        0x23,
        0x45,
        0x67,
        0x89,
        0xab,
        0xcd,
        0xef,
        0x00,
        0x05,
        'h',
        'e',
        'l',
        'l',
        'o',
        0x00,
        0x00,
        0x00,
        0x03,
        'r',
        't',
        'c',
    }, encoded);

    var reader = Reader.init(encoded, .big);
    try std.testing.expectEqual(@as(u8, 0x7f), try reader.readU8());
    try std.testing.expectEqual(@as(u16, 0x1234), try reader.readU16());
    try std.testing.expectEqual(@as(u32, 0x89abcdef), try reader.readU32());
    try std.testing.expectEqual(@as(u64, 0x0123456789abcdef), try reader.readU64());
    try std.testing.expectEqualStrings("hello", try reader.readStringU16());
    try std.testing.expectEqualStrings("rtc", try reader.readStringU32());
    try std.testing.expect(reader.atEnd());
}

test "mixed endian fields" {
    const gpa = std.testing.allocator;
    var writer = Writer.init(gpa, .big);
    defer writer.deinit();

    // HelloRTC mixes network-order ids with host-order string lengths.
    try writer.writeU32With(42, .big);
    try writer.writeU32With(5, .little);
    try writer.writeBytes("hello");

    const encoded = try writer.finish();
    defer gpa.free(encoded);

    var reader = Reader.init(encoded, .big);
    try std.testing.expectEqual(@as(u32, 42), try reader.readU32With(.big));
    try std.testing.expectEqual(@as(u32, 5), try reader.readU32With(.little));
    try std.testing.expectEqualStrings("hello", try reader.readSlice(5));
    try std.testing.expect(reader.atEnd());
}

test "signed i32 encoding preserves two's complement bytes" {
    const gpa = std.testing.allocator;
    var writer = Writer.init(gpa, .big);
    defer writer.deinit();

    try writer.writeI32(-2);
    try writer.writeI32With(-2, .little);

    const encoded = try writer.finish();
    defer gpa.free(encoded);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0xff, 0xff, 0xff, 0xfe, 0xfe, 0xff, 0xff, 0xff },
        encoded,
    );

    var reader = Reader.init(encoded, .big);
    try std.testing.expectEqual(@as(i32, -2), try reader.readI32());
    try std.testing.expectEqual(@as(i32, -2), try reader.readI32With(.little));
    try std.testing.expect(reader.atEnd());
}

test "string length prefixes honor endian and u16 bounds" {
    const gpa = std.testing.allocator;

    var empty_writer = Writer.init(gpa, .big);
    defer empty_writer.deinit();
    try empty_writer.writeStringU16("");
    const empty = try empty_writer.finish();
    defer gpa.free(empty);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, empty);

    var little_writer = Writer.init(gpa, .little);
    defer little_writer.deinit();
    try little_writer.writeStringU16("A");
    const little = try little_writer.finish();
    defer gpa.free(little);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 'A' }, little);

    const max_len: usize = std.math.maxInt(u16);
    const at_limit = try gpa.alloc(u8, max_len);
    defer gpa.free(at_limit);
    @memset(at_limit, 0x5a);

    var boundary_writer = Writer.init(gpa, .big);
    defer boundary_writer.deinit();
    try boundary_writer.writeStringU16(at_limit);
    const boundary = try boundary_writer.finish();
    defer gpa.free(boundary);
    try std.testing.expectEqual(max_len + 2, boundary.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0x5a }, boundary[0..3]);
    try std.testing.expectEqual(@as(u8, 0x5a), boundary[boundary.len - 1]);

    const too_long = try gpa.alloc(u8, max_len + 1);
    defer gpa.free(too_long);
    @memset(too_long, 0x33);

    var rejected_writer = Writer.init(gpa, .big);
    defer rejected_writer.deinit();
    try std.testing.expectError(error.StringTooLong, rejected_writer.writeStringU16(too_long));
    try std.testing.expectEqual(@as(usize, 0), rejected_writer.len());
}

test "truncated input returns an error instead of reading out of bounds" {
    var reader = Reader.init(&.{ 0x01, 0x02 }, .big);
    _ = try reader.readU16();
    try std.testing.expectError(error.Truncated, reader.readU8());

    var short = Reader.init(&.{0x00}, .big);
    try std.testing.expectError(error.Truncated, short.readU16());

    var length = Reader.init(&.{ 0x00, 0x04, 'a' }, .big);
    try std.testing.expectError(error.Truncated, length.readStringU16());
}

test "writer finish transfers ownership" {
    const gpa = std.testing.allocator;
    var writer = Writer.init(gpa, .little);
    defer writer.deinit();

    try writer.writeU32(0xdeadbeef);
    const encoded = try writer.finish();
    defer gpa.free(encoded);

    try std.testing.expectEqualSlices(u8, &.{ 0xef, 0xbe, 0xad, 0xde }, encoded);
    try std.testing.expectEqual(@as(usize, 0), writer.len());
}
