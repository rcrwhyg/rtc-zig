//! Hexadecimal text and hexdump rendering.
//!
//! `std.fmt` provides comptime-sized encoding (`bytesToHex`), caller-buffered
//! decoding (`hexToBytes`) and digit parsing (`charToDigit`), but the
//! BufferViewer lesson also needs a runtime-length allocating encoder, tolerant
//! parsing with diagnostics, and an `xxd`-compatible hex + ASCII dump.
//!
//! Reference: `davidapp/rtcbook/Common/Base/DBuffer.cpp` (`ToHexString`,
//! `ToHexList`, `IsValidHexStr`, `InitWithHexString`). `ToHexList` adds an
//! extra final newline upstream; this port omits the blank line by default
//! and offers `legacy_trailing_newline` for comparison (`U-HEX-NEWLINE` in
//! `doc/rtcbook/reference-defects.md`).

const std = @import("std");

/// Why a hex text could not be decoded. Mirrors the reason codes of
/// `DBuffer::IsValidHexStr`: zero length, invalid character, invalid length.
pub const ParseError = error{
    /// No hex digits were found (empty input, or whitespace only).
    Empty,
    /// A character that is neither a hex digit nor whitespace.
    InvalidCharacter,
    /// An odd number of hex digits, so the last nibble has no pair.
    OddLength,
};

pub const EncodeError = error{
    /// Twice the byte count does not fit in `usize`.
    Overflow,
    /// `encodeInto` requires an output slice of exactly `2 * data.len` bytes.
    InvalidOutputLength,
};

/// Result of `validate`. Unlike `ParseError` it carries enough detail to
/// explain the failure to a user.
pub const Validated = union(enum) {
    /// Number of hex digits found.
    ok: usize,
    empty,
    invalid: struct { index: usize, byte: u8 },
    /// The odd digit count that was found.
    odd: usize,
};

pub const DumpStyle = enum {
    /// `xxd` compatible: offset, hex pairs, ASCII column.
    xxd,
    /// `DBuffer::ToHexList`: space-separated bytes, `width` per line.
    list,
    /// `DBuffer::ToHexString`: one continuous run of digits.
    raw,
};

pub const DumpOptions = struct {
    style: DumpStyle = .xxd,
    /// Bytes per line for `xxd` and `list`. Zero is treated as one.
    width: usize = 16,
    case: std.fmt.Case = .lower,
    /// Reproduce the unconditional final `D_LINES` of `DBuffer::ToHexList`.
    /// Upstream appends it after the loop, so a length that is an exact
    /// multiple of `width` ends with two newlines (one blank line). Only
    /// affects `.list`; see `U-HEX-NEWLINE` in
    /// `doc/rtcbook/reference-defects.md`.
    legacy_trailing_newline: bool = false,
};

const upper_digits = "0123456789ABCDEF";
const lower_digits = "0123456789abcdef";

/// Returns twice `byte_count`, or `error.Overflow` instead of wrapping.
pub fn encodedLen(byte_count: usize) error{Overflow}!usize {
    return std.math.mul(usize, byte_count, 2);
}

/// Whitespace accepted between hex digits. Matches `DBuffer::IsValidHexStr`,
/// which allows space, CR, LF and TAB.
pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\r' or c == '\n' or c == '\t';
}

/// Scans `text` without allocating.
pub fn validate(text: []const u8) Validated {
    var digits: usize = 0;
    for (text, 0..) |c, index| {
        if (isSpace(c)) continue;
        if (!std.ascii.isHex(c)) return .{ .invalid = .{ .index = index, .byte = c } };
        digits += 1;
    }
    if (digits == 0) return .empty;
    if (digits % 2 != 0) return .{ .odd = digits };
    return .{ .ok = digits };
}

/// Decodes hex text, ignoring whitespace. The returned slice is owned by the
/// caller.
pub fn decodeAlloc(gpa: std.mem.Allocator, text: []const u8) (ParseError || std.mem.Allocator.Error)![]u8 {
    const digits = switch (validate(text)) {
        .ok => |count| count,
        .empty => return error.Empty,
        .invalid => return error.InvalidCharacter,
        .odd => return error.OddLength,
    };
    return decodeValidated(gpa, text, digits);
}

fn decodeValidated(
    gpa: std.mem.Allocator,
    text: []const u8,
    digit_count: usize,
) (error{InvalidCharacter} || std.mem.Allocator.Error)![]u8 {
    const out = try gpa.alloc(u8, digit_count / 2);
    errdefer gpa.free(out);

    var out_index: usize = 0;
    var high: ?u8 = null;
    for (text) |c| {
        if (isSpace(c)) continue;
        const value = std.fmt.charToDigit(c, 16) catch return error.InvalidCharacter;
        if (high) |h| {
            out[out_index] = h * 16 + value;
            out_index += 1;
            high = null;
        } else {
            high = value;
        }
    }
    return out;
}

/// Decodes `text`, or writes a human-readable explanation to `writer` and
/// returns null. Parse failures are reported through `writer`, not as errors.
pub fn decodeOrReport(writer: *std.Io.Writer, gpa: std.mem.Allocator, text: []const u8) !?[]u8 {
    const digits = switch (validate(text)) {
        .ok => |count| count,
        .empty => {
            try writer.writeAll("Not HEX: no hex digits in the argument\n");
            return null;
        },
        .invalid => |bad| {
            try writer.print(
                "Not HEX: byte 0x{X:0>2} at offset {d} is not a hex digit\n",
                .{ bad.byte, bad.index },
            );
            return null;
        },
        .odd => |digits| {
            try writer.print("Not HEX: {d} hex digits, the count must be even\n", .{digits});
            return null;
        },
    };

    return decodeValidated(gpa, text, digits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCharacter => {
            try writer.writeAll("Not HEX: input contains an invalid character\n");
            return null;
        },
    };
}

/// Writes `2 * data.len` hex digits into `out`.
pub fn encodeInto(out: []u8, data: []const u8, case: std.fmt.Case) EncodeError!void {
    const required = try encodedLen(data.len);
    if (out.len != required) return error.InvalidOutputLength;
    encodeExact(out, data, case);
}

fn encodeExact(out: []u8, data: []const u8, case: std.fmt.Case) void {
    std.debug.assert(out.len == 2 * data.len);
    const digits = digitsFor(case);
    for (data, 0..) |byte, i| {
        out[i * 2] = digits[byte >> 4];
        out[i * 2 + 1] = digits[byte & 0x0f];
    }
}

/// Allocates and returns the `2 * data.len` hex digits for `data`.
pub fn encodeAlloc(
    gpa: std.mem.Allocator,
    data: []const u8,
    case: std.fmt.Case,
) (error{Overflow} || std.mem.Allocator.Error)![]u8 {
    const out = try gpa.alloc(u8, try encodedLen(data.len));
    encodeExact(out, data, case);
    return out;
}

/// Renders `data` to `writer`. Empty input produces no output.
pub fn write(writer: *std.Io.Writer, data: []const u8, options: DumpOptions) !void {
    if (data.len == 0) return;
    const width = @max(options.width, 1);
    switch (options.style) {
        .raw => {
            for (data) |byte| try writeHexByte(writer, byte, options.case);
            try writer.writeByte('\n');
        },
        .list => {
            for (data, 0..) |byte, i| {
                try writeHexByte(writer, byte, options.case);
                try writer.writeByte(' ');
                if ((i + 1) % width == 0) try writer.writeByte('\n');
            }
            // Upstream always appends one newline, even after a complete line.
            if (data.len % width != 0 or options.legacy_trailing_newline) {
                try writer.writeByte('\n');
            }
        },
        .xxd => try writeXxd(writer, data, width, options.case),
    }
}

/// Byte-for-byte the layout of `xxd`: eight-digit offset, hex pairs grouped by
/// two bytes, two spaces, then ASCII with non-printables replaced by `.`.
fn writeXxd(writer: *std.Io.Writer, data: []const u8, width: usize, case: std.fmt.Case) !void {
    var offset: usize = 0;
    while (offset < data.len) : (offset += width) {
        const line = data[offset..@min(offset + width, data.len)];

        try writer.print("{x:0>8}: ", .{offset});
        for (0..width) |column| {
            if (column != 0 and column % 2 == 0) try writer.writeByte(' ');
            if (column < line.len) {
                try writeHexByte(writer, line[column], case);
            } else {
                try writer.writeAll("  ");
            }
        }

        try writer.writeAll("  ");
        for (line) |byte| try writer.writeByte(if (isPrintable(byte)) byte else '.');
        try writer.writeByte('\n');
    }
}

/// `xxd` treats the C locale printable range as `0x20..=0x7e`.
pub fn isPrintable(byte: u8) bool {
    return byte >= 0x20 and byte <= 0x7e;
}

fn digitsFor(case: std.fmt.Case) *const [16]u8 {
    return switch (case) {
        .lower => lower_digits,
        .upper => upper_digits,
    };
}

fn writeHexByte(writer: *std.Io.Writer, byte: u8, case: std.fmt.Case) !void {
    const digits = digitsFor(case);
    const pair = [2]u8{ digits[byte >> 4], digits[byte & 0x0f] };
    try writer.writeAll(&pair);
}

fn dumpAlloc(gpa: std.mem.Allocator, data: []const u8, options: DumpOptions) ![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(gpa);
    errdefer allocating.deinit();
    try write(&allocating.writer, data, options);
    return allocating.toOwnedSlice();
}

test "encode upper and lower" {
    const gpa = std.testing.allocator;
    const value = [_]u8{ 0x00, 0x0f, 0xa5, 0xff };

    const upper = try encodeAlloc(gpa, &value, .upper);
    defer gpa.free(upper);
    try std.testing.expectEqualStrings("000FA5FF", upper);

    const lower = try encodeAlloc(gpa, &value, .lower);
    defer gpa.free(lower);
    try std.testing.expectEqualStrings("000fa5ff", lower);

    var too_short: [1]u8 = undefined;
    try std.testing.expectError(error.InvalidOutputLength, encodeInto(&too_short, "a", .lower));
    try std.testing.expectError(error.Overflow, encodedLen(std.math.maxInt(usize)));
}

test "validate accepts whitespace and both cases" {
    try std.testing.expectEqual(Validated{ .ok = 6 }, validate("DE AD be"));
    try std.testing.expectEqual(Validated{ .ok = 4 }, validate("\tde\r\nad \n"));
    try std.testing.expectEqual(Validated{ .ok = 2 }, validate("ff"));
}

test "validate reports the three failure modes" {
    try std.testing.expectEqual(Validated.empty, validate(""));
    try std.testing.expectEqual(Validated.empty, validate("  \r\n\t"));

    const invalid = validate("DE XY");
    try std.testing.expectEqual(@as(usize, 3), invalid.invalid.index);
    try std.testing.expectEqual(@as(u8, 'X'), invalid.invalid.byte);

    try std.testing.expectEqual(Validated{ .odd = 3 }, validate("ABC"));
    try std.testing.expectEqual(Validated{ .odd = 1 }, validate("A "));
}

test "decodeOrReport explains failures and returns null" {
    const gpa = std.testing.allocator;

    var ok_buffer: [16]u8 = undefined;
    var ok_writer = std.Io.Writer.fixed(&ok_buffer);
    const decoded = try decodeOrReport(&ok_writer, gpa, "DE AD");
    try std.testing.expect(decoded != null);
    defer gpa.free(decoded.?);
    try std.testing.expectEqualSlices(u8, "\xde\xad", decoded.?);

    var err_buffer: [96]u8 = undefined;
    var err_writer = std.Io.Writer.fixed(&err_buffer);
    try std.testing.expect((try decodeOrReport(&err_writer, gpa, "ABC")) == null);
    try std.testing.expectEqualStrings(
        "Not HEX: 3 hex digits, the count must be even\n",
        err_buffer[0..err_writer.end],
    );

    var invalid_buffer: [96]u8 = undefined;
    var invalid_writer = std.Io.Writer.fixed(&invalid_buffer);
    try std.testing.expect((try decodeOrReport(&invalid_writer, gpa, "0\x1b")) == null);
    try std.testing.expectEqualStrings(
        "Not HEX: byte 0x1B at offset 1 is not a hex digit\n",
        invalid_buffer[0..invalid_writer.end],
    );
}

test "decode mirrors InitWithHexString" {
    const gpa = std.testing.allocator;
    const decoded = try decodeAlloc(gpa, "48 65 6c 6C 6F\r\n2C\t20");
    defer gpa.free(decoded);
    try std.testing.expectEqualStrings("Hello, ", decoded);

    try std.testing.expectError(error.Empty, decodeAlloc(gpa, ""));
    try std.testing.expectError(error.InvalidCharacter, decodeAlloc(gpa, "0G"));
    try std.testing.expectError(error.OddLength, decodeAlloc(gpa, "ABC"));
}

test "xxd layout matches xxd output" {
    const gpa = std.testing.allocator;
    // Zig 0.17 has no `**` array repeat operator; `@splat` fills a fixed array.
    const pad34: [34]u8 = @splat(' ');

    const short = try dumpAlloc(gpa, "abc", .{});
    defer gpa.free(short);
    try std.testing.expectEqualStrings("00000000: 6162 63" ++ pad34 ++ "abc\n", short);

    const full = try dumpAlloc(gpa, "Hello, RTC!\n\x00\x00\x00\x00", .{});
    defer gpa.free(full);
    try std.testing.expectEqualStrings(
        "00000000: 4865 6c6c 6f2c 2052 5443 210a 0000 0000  Hello, RTC!.....\n",
        full,
    );
}

test "xxd printable range and partial width" {
    const gpa = std.testing.allocator;

    const nonprint = try dumpAlloc(gpa, "\x00\x01\x1f\x20\x7e\x7f\xffHello", .{});
    defer gpa.free(nonprint);
    const pad12: [12]u8 = @splat(' ');
    try std.testing.expectEqualStrings(
        "00000000: 0001 1f20 7e7f ff48 656c 6c6f" ++ pad12 ++ "... ~..Hello\n",
        nonprint,
    );

    const odd_width = try dumpAlloc(gpa, "abcdefgh", .{ .width = 5 });
    defer gpa.free(odd_width);
    const pad7: [7]u8 = @splat(' ');
    try std.testing.expectEqualStrings(
        "00000000: 6162 6364 65  abcde\n" ++
            "00000005: 6667 68" ++ pad7 ++ "fgh\n",
        odd_width,
    );
}

test "xxd offset grows past one line" {
    const gpa = std.testing.allocator;
    const line = "0123456789abcdef";
    const two_lines = line ++ line;

    const dump = try dumpAlloc(gpa, two_lines, .{});
    defer gpa.free(dump);
    try std.testing.expectEqualStrings(
        "00000000: 3031 3233 3435 3637 3839 6162 6364 6566  0123456789abcdef\n" ++
            "00000010: 3031 3233 3435 3637 3839 6162 6364 6566  0123456789abcdef\n",
        dump,
    );
}

test "list and raw styles follow the C++ renderings" {
    const gpa = std.testing.allocator;

    const list = try dumpAlloc(gpa, "Hello, RTC!\n", .{ .style = .list, .case = .upper });
    defer gpa.free(list);
    try std.testing.expectEqualStrings(
        "48 65 6C 6C 6F 2C 20 52 54 43 21 0A \n",
        list,
    );

    const wrapped = try dumpAlloc(gpa, "abcdefgh", .{ .style = .list, .case = .lower, .width = 4 });
    defer gpa.free(wrapped);
    try std.testing.expectEqualStrings("61 62 63 64 \n65 66 67 68 \n", wrapped);

    const raw = try dumpAlloc(gpa, "abc", .{ .style = .raw, .case = .upper });
    defer gpa.free(raw);
    try std.testing.expectEqualStrings("616263\n", raw);
}

test "legacy list keeps the upstream trailing blank line" {
    const gpa = std.testing.allocator;

    // Complete lines: upstream ends with the loop's newline plus its own.
    const aligned = try dumpAlloc(gpa, "abcdefgh", .{
        .style = .list,
        .case = .lower,
        .width = 4,
        .legacy_trailing_newline = true,
    });
    defer gpa.free(aligned);
    try std.testing.expectEqualStrings("61 62 63 64 \n65 66 67 68 \n\n", aligned);

    // Partial line: only one newline either way.
    const partial = try dumpAlloc(gpa, "abcdef", .{
        .style = .list,
        .case = .lower,
        .width = 4,
        .legacy_trailing_newline = true,
    });
    defer gpa.free(partial);
    try std.testing.expectEqualStrings("61 62 63 64 \n65 66 \n", partial);

    // The default stays cleaned up.
    const cleaned = try dumpAlloc(gpa, "abcdefgh", .{
        .style = .list,
        .case = .lower,
        .width = 4,
    });
    defer gpa.free(cleaned);
    try std.testing.expectEqualStrings("61 62 63 64 \n65 66 67 68 \n", cleaned);
}

test "empty data produces no output" {
    const gpa = std.testing.allocator;
    const dump = try dumpAlloc(gpa, "", .{});
    defer gpa.free(dump);
    try std.testing.expectEqualStrings("", dump);
}
