//! Strict UTF-8 scanning with precise failure reasons.
//!
//! `std.unicode` validates UTF-8 and exposes specific decoding errors, but it
//! does not provide a whole-slice scanner that reports the first failing byte,
//! its reason, and codepoint statistics. A text viewer needs that information
//! so the user can jump to the offending byte.
//!
//! Reference: `davidapp/rtcbook/Common/Base/DUTF8.cpp`. That implementation follows the
//! pre-RFC 3629 table and accepts 5- and 6-byte forms, does not reject overlong
//! encodings or surrogate halves, and stops at the first `\\0` byte. This module
//! deliberately diverges: it is strict RFC 3629 and treats the input as a byte
//! slice, never as a NUL-terminated string. Registered as `U-UTF8-LENIENT` and
//! `U-UTF8-BOUNDS` in `doc/rtcbook/reference-defects.md`.

const std = @import("std");

/// Why a byte sequence is not valid UTF-8.
pub const Reason = enum {
    /// The input ends in the middle of a multi-byte sequence.
    truncated,
    /// The lead byte cannot start a UTF-8 sequence
    /// (`0x80..0xBF` continuation, or `0xF8..0xFF`).
    invalid_start,
    /// A continuation byte is missing or malformed.
    invalid_continuation,
    /// The sequence encodes a value that needs fewer bytes.
    overlong,
    /// The sequence encodes a UTF-16 surrogate (`U+D800..U+DFFF`).
    surrogate,
    /// The sequence encodes a value above `U+10FFFF`.
    out_of_range,
};

pub const Failure = struct {
    offset: usize,
    reason: Reason,
    /// The bytes at the failure, up to four, borrowed from the input.
    bytes: []const u8,
};

pub const Unit = struct {
    offset: usize,
    cp: u21,
    len: u3,
};

pub const DecodeError = error{
    Truncated,
    InvalidStart,
    InvalidContinuation,
    Overlong,
    Surrogate,
    OutOfRange,
};

const StdDecodeError = error{
    Utf8ExpectedContinuation,
    Utf8OverlongEncoding,
    Utf8EncodesSurrogateHalf,
    Utf8CodepointTooLarge,
};

pub const Stats = struct {
    /// First problem found, or null when the entire input is valid.
    failure: ?Failure,
    codepoints: usize,
    /// Units that fit in one byte.
    ascii: usize,
    /// Longest sequence seen; zero for empty input.
    max_sequence: u3,

    pub fn isValid(self: Stats) bool {
        return self.failure == null;
    }
};

/// Decodes the single unit starting at `index`. `index` must be less than
/// `data.len`, otherwise the result is `error.Truncated`.
pub fn decodeAt(data: []const u8, index: usize) DecodeError!Unit {
    if (index >= data.len) return error.Truncated;

    const first = data[index];
    const len = std.unicode.utf8ByteSequenceLength(first) catch return error.InvalidStart;
    if (index + len > data.len) return error.Truncated;

    const cp: u21 = switch (len) {
        1 => first,
        2 => std.unicode.utf8Decode2(data[index..][0..2].*) catch |err| return mapError(err),
        3 => std.unicode.utf8Decode3(data[index..][0..3].*) catch |err| return mapError(err),
        4 => std.unicode.utf8Decode4(data[index..][0..4].*) catch |err| return mapError(err),
        else => return error.InvalidStart,
    };
    return .{ .offset = index, .cp = cp, .len = len };
}

/// Scans the whole input, stopping at the first failure.
pub fn analyze(data: []const u8) Stats {
    var stats: Stats = .{
        .failure = null,
        .codepoints = 0,
        .ascii = 0,
        .max_sequence = 0,
    };

    var index: usize = 0;
    while (index < data.len) {
        const unit = decodeAt(data, index) catch |err| {
            stats.failure = .{
                .offset = index,
                .reason = reasonOf(err),
                .bytes = data[index..@min(index + 4, data.len)],
            };
            return stats;
        };
        stats.codepoints += 1;
        if (unit.len == 1) stats.ascii += 1;
        stats.max_sequence = @max(stats.max_sequence, unit.len);
        index += unit.len;
    }
    return stats;
}

/// Human-readable name for a failure reason, suitable for CLI output.
pub fn describe(reason: Reason) []const u8 {
    return switch (reason) {
        .truncated => "truncated sequence at end of input",
        .invalid_start => "byte cannot start a UTF-8 sequence",
        .invalid_continuation => "missing or malformed continuation byte",
        .overlong => "overlong encoding (value fits in fewer bytes)",
        .surrogate => "encodes a UTF-16 surrogate half",
        .out_of_range => "codepoint above U+10FFFF",
    };
}

fn reasonOf(err: DecodeError) Reason {
    return switch (err) {
        error.Truncated => .truncated,
        error.InvalidStart => .invalid_start,
        error.InvalidContinuation => .invalid_continuation,
        error.Overlong => .overlong,
        error.Surrogate => .surrogate,
        error.OutOfRange => .out_of_range,
    };
}

fn mapError(err: StdDecodeError) DecodeError {
    return switch (err) {
        error.Utf8ExpectedContinuation => error.InvalidContinuation,
        error.Utf8OverlongEncoding => error.Overlong,
        error.Utf8EncodesSurrogateHalf => error.Surrogate,
        error.Utf8CodepointTooLarge => error.OutOfRange,
    };
}

test "ascii input is one unit per byte" {
    const stats = analyze("Hello, RTC!");
    try std.testing.expect(stats.isValid());
    try std.testing.expect(stats.failure == null);
    try std.testing.expectEqual(@as(usize, 11), stats.codepoints);
    try std.testing.expectEqual(@as(usize, 11), stats.ascii);
    try std.testing.expectEqual(@as(u3, 1), stats.max_sequence);
}

test "mixed widths and the boundaries between them" {
    // 2-byte U+00E9, 3-byte U+4F60, 4-byte U+1F3A5.
    const data = "\xc3\xa9\xe4\xbd\xa0\xf0\x9f\x8e\xa5";
    const stats = analyze(data);
    try std.testing.expect(stats.isValid());
    try std.testing.expectEqual(@as(usize, 3), stats.codepoints);
    try std.testing.expectEqual(@as(usize, 0), stats.ascii);
    try std.testing.expectEqual(@as(u3, 4), stats.max_sequence);

    const first = try decodeAt(data, 0);
    try std.testing.expectEqual(@as(u21, 0x00e9), first.cp);
    try std.testing.expectEqual(@as(u3, 2), first.len);

    const second = try decodeAt(data, 2);
    try std.testing.expectEqual(@as(u21, 0x4f60), second.cp);

    const third = try decodeAt(data, 5);
    try std.testing.expectEqual(@as(u21, 0x1f3a5), third.cp);
    try std.testing.expectEqual(@as(u3, 4), third.len);
}

test "empty input is valid and has no units" {
    const stats = analyze("");
    try std.testing.expect(stats.isValid());
    try std.testing.expectEqual(@as(usize, 0), stats.codepoints);
    try std.testing.expectEqual(@as(u3, 0), stats.max_sequence);
}

test "embedded NUL is data, not a terminator" {
    const stats = analyze("a\x00b");
    try std.testing.expect(stats.isValid());
    try std.testing.expectEqual(@as(usize, 3), stats.codepoints);
}

test "overlong encoding is rejected" {
    // C0 80 is the overlong form of U+0000.
    const stats = analyze("\xc0\x80");
    try std.testing.expect(!stats.isValid());
    try std.testing.expectEqual(@as(usize, 0), stats.failure.?.offset);
    try std.testing.expectEqual(Reason.overlong, stats.failure.?.reason);
    try std.testing.expectEqualSlices(u8, "\xc0\x80", stats.failure.?.bytes);
}

test "surrogate half is rejected" {
    // ED A0 80 is the UTF-8 encoding of U+D800.
    const stats = analyze("\xed\xa0\x80");
    try std.testing.expect(!stats.isValid());
    try std.testing.expectEqual(Reason.surrogate, stats.failure.?.reason);
}

test "codepoint above U+10FFFF is rejected" {
    // F4 90 80 80 is U+110000.
    const stats = analyze("\xf4\x90\x80\x80");
    try std.testing.expect(!stats.isValid());
    try std.testing.expectEqual(Reason.out_of_range, stats.failure.?.reason);
}

test "invalid lead byte is located precisely" {
    const stats = analyze("ab\xffc");
    try std.testing.expect(!stats.isValid());
    try std.testing.expectEqual(@as(usize, 2), stats.failure.?.offset);
    try std.testing.expectEqual(Reason.invalid_start, stats.failure.?.reason);
    try std.testing.expectEqualSlices(u8, "\xffc", stats.failure.?.bytes);
}

test "truncated tail is rejected" {
    const stats = analyze("ok\xe4\xbd");
    try std.testing.expect(!stats.isValid());
    try std.testing.expectEqual(@as(usize, 2), stats.failure.?.offset);
    try std.testing.expectEqual(Reason.truncated, stats.failure.?.reason);

    const single = analyze("\xe4");
    try std.testing.expectEqual(Reason.truncated, single.failure.?.reason);
}

test "missing continuation is distinguished from truncation" {
    const stats = analyze("\xe4\x41\x42");
    try std.testing.expect(!stats.isValid());
    try std.testing.expectEqual(Reason.invalid_continuation, stats.failure.?.reason);
}

test "five and six byte legacy forms are invalid starts" {
    // DUTF8::isUTF8Lead32 still accepts these; RFC 3629 does not.
    try std.testing.expectEqual(Reason.invalid_start, analyze("\xf8\x88\x80\x80\x80").failure.?.reason);
    try std.testing.expectEqual(Reason.invalid_start, analyze("\xfc\x84\x80\x80\x80\x80").failure.?.reason);
}

test "decodeAt past the end reports truncation" {
    try std.testing.expectError(error.Truncated, decodeAt("a", 1));
    try std.testing.expectError(error.Truncated, decodeAt("", 0));
}

test "stats agree with std validation" {
    const samples = [_][]const u8{
        "",
        "plain ascii",
        "\xc3\xa9",
        "\xe4\xbd\xa0\xe5\xa5\xbd",
        "\xf0\x9f\x8e\xa5",
        "\xc0\x80",
        "\xed\xa0\x80",
        "\xe4",
        "\xff",
        "a\x00b",
    };
    for (samples) |sample| {
        try std.testing.expectEqual(std.unicode.utf8ValidateSlice(sample), analyze(sample).isValid());
    }

    const valid_sequences = [_][]const u8{
        "\xc3\xa9",
        "\xe4\xbd\xa0",
        "\xf0\x9f\x8e\xa5",
    };
    for (valid_sequences) |sequence| {
        for (0..sequence.len) |len| {
            const prefix = sequence[0..len];
            try std.testing.expectEqual(std.unicode.utf8ValidateSlice(prefix), analyze(prefix).isValid());
        }
    }

    var single: [1]u8 = undefined;
    for (0..256) |byte| {
        single[0] = @intCast(byte);
        try std.testing.expectEqual(
            std.unicode.utf8ValidateSlice(&single),
            analyze(&single).isValid(),
        );
    }

    var pair: [2]u8 = undefined;
    for (0..256) |first| {
        pair[0] = @intCast(first);
        for (0..256) |second| {
            pair[1] = @intCast(second);
            try std.testing.expectEqual(
                std.unicode.utf8ValidateSlice(&pair),
                analyze(&pair).isValid(),
            );
        }
    }
}
