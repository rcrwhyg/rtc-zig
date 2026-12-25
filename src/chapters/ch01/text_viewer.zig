//! Text viewer lesson (book ch01 / 1.3.3; upstream `ch01/02_TextViewer`).
//!
//! The C++ sample is a Win32 dialog that converts the same text between ANSI
//! (GBK), UTF-16LE and UTF-8 and shows the hex of each. This port keeps the
//! UTF-8 and UTF-16LE sides and replaces the dialog with a report:
//! validation, codepoint statistics, and the exact byte offset of the first
//! invalid sequence.
//!
//! GBK is deliberately not implemented: Zig's standard library has no codepage
//! tables, and embedding one would add hundreds of kilobytes for a legacy
//! encoding. See `doc/rtc/foundations.md` section 2.1.
//!
//! Output is ASCII only, including the codepoint table, so it survives any
//! console codepage.
//!
//! Run:
//!   rtc-zig run ch01/02_text_viewer
//!   rtc-zig run ch01/02_text_viewer -- --text "hello"
//!   rtc-zig run ch01/02_text_viewer -- --hex "E4BDA0E5A5BD"
//!   rtc-zig run ch01/02_text_viewer -- --file README.md --show 8 --dump
//!   rtc-zig run ch01/02_text_viewer -- --hex "C080" --encodings

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const file = @import("../../common/file.zig");
const hex = @import("../../common/hex.zig");
const utf8 = @import("../../common/utf8.zig");

/// A, U+00E9, U+4F60, U+1F3A5, "RTC": one 1-, 2-, 3- and 4-byte sequence.
/// Written with escapes so the lesson source stays ASCII.
const sample = "A\xc3\xa9\xe4\xbd\xa0\xf0\x9f\x8e\xa5RTC";

const ReportOptions = struct {
    /// Number of codepoints to list individually.
    show: u32 = 16,
    /// Print the UTF-8 / UTF-16LE byte encodings.
    encodings: bool = false,
    /// Print an xxd-style dump of the raw bytes.
    dump: bool = false,
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const options: ReportOptions = .{
        .show = try args.u32Value(argv, "--show", 16),
        .encodings = args.flag(argv, "--encodings"),
        .dump = args.flag(argv, "--dump"),
    };

    var owned: ?[]u8 = null;
    defer if (owned) |bytes| ctx.gpa.free(bytes);

    var source: []const u8 = "built-in sample";
    var data: []const u8 = sample;

    if (args.value(argv, "--file")) |path| {
        const limit = try args.u32Value(argv, "--limit", @intCast(file.default_limit));
        const bytes = file.readPrefix(ctx.io, ctx.gpa, path, limit) catch |err| {
            try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
            return;
        };
        owned = bytes;
        data = bytes;
        source = path;
    } else if (args.value(argv, "--hex")) |text| {
        const bytes = try hex.decodeOrReport(ctx.stdout, ctx.gpa, text) orelse return;
        owned = bytes;
        data = bytes;
        source = "hex argument";
    } else if (args.value(argv, "--text")) |text| {
        data = text;
        source = "--text argument";
    }

    try report(ctx, source, data, options);
}

fn report(ctx: Context, source: []const u8, data: []const u8, options: ReportOptions) !void {
    const out = ctx.stdout;
    const stats = utf8.analyze(data);

    try out.print("source: {s}\n", .{source});
    try out.print("bytes : {d}\n", .{data.len});
    try out.print("valid : {s}\n", .{if (stats.valid) "yes" else "no"});

    if (stats.valid) {
        try out.print("kind  : {s}\n", .{kindOf(stats)});
        try out.print(
            "count : {d} codepoint(s), {d} ASCII, longest sequence {d}\n",
            .{ stats.codepoints, stats.ascii, stats.max_sequence },
        );
    } else {
        const failure = stats.failure.?;
        try out.print("reason: {s}\n", .{utf8.describe(failure.reason)});
        try out.print("offset: {d} (0x{X})\n", .{ failure.offset, failure.offset });
        try out.print("bytes : ", .{});
        try writeHex(out, failure.bytes);
        try out.print("decoded before failure: {d} codepoint(s)\n", .{stats.codepoints});
    }

    try writeUnits(out, data, options.show);

    if (options.encodings) try writeEncodings(ctx, data, stats.valid);
    if (options.dump) try hex.write(out, data, .{});
}

fn kindOf(stats: utf8.Stats) []const u8 {
    if (stats.codepoints == 0) return "empty";
    if (stats.ascii == stats.codepoints) return "ASCII";
    return "UTF-8 (multibyte present)";
}

/// Lists the first `limit` codepoints. Only printable ASCII is echoed as a
/// character; anything else prints `-`, so the output stays codepage safe.
fn writeUnits(writer: *std.Io.Writer, data: []const u8, limit: u32) !void {
    if (limit == 0 or data.len == 0) return;

    var index: usize = 0;
    var shown: u32 = 0;
    var header_written = false;

    while (index < data.len and shown < limit) {
        const unit = utf8.decodeAt(data, index) catch break;
        if (!header_written) {
            try writer.writeAll("\noffset  bytes          codepoint  text\n");
            header_written = true;
        }

        // `unit.len` is u3; multiply as usize so 4*2 does not overflow.
        const byte_len = @as(usize, unit.len);
        var buffer: [8]u8 = undefined;
        hex.encodeInto(buffer[0 .. byte_len * 2], data[index..][0..byte_len], .upper);

        try writer.print("{d:<7} {s:<14} U+{X:0>4}     {c}\n", .{
            unit.offset,
            buffer[0 .. byte_len * 2],
            unit.cp,
            if (isPrintableAscii(unit.cp)) @as(u8, @intCast(unit.cp)) else '-',
        });

        index += byte_len;
        shown += 1;
    }

    if (!header_written) return;
    if (index < data.len) {
        try writer.print("... {d} byte(s) not shown\n", .{data.len - index});
    }
}

fn writeEncodings(ctx: Context, data: []const u8, valid: bool) !void {
    const out = ctx.stdout;
    try out.writeAll("\nencodings:\n");

    try out.writeAll("  UTF-8    : ");
    try hex.write(out, data, .{ .style = .raw, .case = .upper });

    if (!valid) {
        try out.writeAll("  UTF-16LE : skipped, input is not valid UTF-8\n");
        return;
    }

    const utf16 = try std.unicode.utf8ToUtf16LeAlloc(ctx.gpa, data);
    defer ctx.gpa.free(utf16);

    const le_bytes = try ctx.gpa.alloc(u8, utf16.len * 2);
    defer ctx.gpa.free(le_bytes);
    for (utf16, 0..) |unit, i| {
        std.mem.writeInt(u16, le_bytes[i * 2 ..][0..2], unit, .little);
    }

    try out.writeAll("  UTF-16LE : ");
    try hex.write(out, le_bytes, .{ .style = .raw, .case = .upper });

    try out.writeAll("  GBK      : not implemented, see doc/rtc/foundations.md 2.1\n");
}

fn writeHex(writer: *std.Io.Writer, data: []const u8) !void {
    var buffer: [8]u8 = undefined;
    // Annotate as usize: `@min(usize, 4)` narrows to u3 in 0.17, and
    // `u3 * 2` overflows once four bytes are shown.
    const shown: usize = @min(data.len, buffer.len / 2);
    hex.encodeInto(buffer[0 .. shown * 2], data[0..shown], .upper);
    try writer.print("{s}", .{buffer[0 .. shown * 2]});
    if (shown < data.len) try writer.writeAll(" ...");
    try writer.writeByte('\n');
}

fn isPrintableAscii(cp: u21) bool {
    return cp >= 0x20 and cp <= 0x7e;
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Text viewer: validate UTF-8, count codepoints, locate bad bytes.
        \\Reference: davidapp/rtcbook/ch01/02_TextViewer, davidapp/rtcbook/Common/Base/DUTF8.cpp
        \\
        \\Usage:
        \\  rtc-zig run ch01/02_text_viewer [options]
        \\
        \\Input (default: built-in mixed-width sample):
        \\  --text <string>    analyze the argument bytes
        \\  --hex "<digits>"   decode hex text first
        \\  --file <path>      analyze the first --limit bytes of a file
        \\  --limit <n>        file bytes to read (default 102400)
        \\
        \\Output:
        \\  --show <n>         codepoints to list (default 16, 0 to skip)
        \\  --encodings        show UTF-8 and UTF-16LE bytes
        \\  --dump             also print an xxd-style dump
        \\
        \\Notes:
        \\  Validation is strict RFC 3629: overlong forms, surrogate halves,
        \\  values above U+10FFFF and legacy 5/6-byte sequences are rejected.
        \\  DUTF8.cpp accepts the 5/6-byte forms and stops at the first NUL.
        \\
    );
}

test "report marks a valid mixed-width sample" {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);

    const stats = utf8.analyze(sample);
    try std.testing.expect(stats.valid);
    try std.testing.expectEqual(@as(usize, 7), stats.codepoints);
    try std.testing.expectEqual(@as(usize, 4), stats.ascii);
    try std.testing.expectEqual(@as(u3, 4), stats.max_sequence);

    // u3 arithmetic: 4 * 2 must not overflow when widened to usize.
    try std.testing.expectEqual(@as(usize, 8), @as(usize, stats.max_sequence) * 2);

    try writeUnits(&writer, sample, 3);
    try std.testing.expectEqualStrings(
        "\noffset  bytes          codepoint  text\n" ++
            "0       41             U+0041     A\n" ++
            "1       C3A9           U+00E9     -\n" ++
            "3       E4BDA0         U+4F60     -\n" ++
            "... 7 byte(s) not shown\n",
        buffer[0..writer.end],
    );
}

test "invalid input is located and truncated listing stops" {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);

    try writeUnits(&writer, "ab\xffc", 16);
    try std.testing.expectEqualStrings(
        "\noffset  bytes          codepoint  text\n" ++
            "0       61             U+0061     a\n" ++
            "1       62             U+0062     b\n" ++
            "... 2 byte(s) not shown\n",
        buffer[0..writer.end],
    );
}

test "listing prints nothing when the first byte is invalid" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);

    try writeUnits(&writer, "\xffabc", 16);
    try std.testing.expectEqualStrings("", buffer[0..writer.end]);
}
