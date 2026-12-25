//! Buffer viewer lesson (book ch01 / 1.2.3; upstream `ch01/01_BufferViewer`).
//!
//! The C++ sample is a Win32 dialog that converts between hex text, Base64 and
//! raw bytes, and can dump the first 100 KiB of a file. This port keeps the
//! same operations on the command line and adds an `xxd`-compatible dump.
//!
//! Run:
//!   rtc-zig run ch01/01_buffer_viewer
//!   rtc-zig run ch01/01_buffer_viewer -- --file README.md --limit 64
//!   rtc-zig run ch01/01_buffer_viewer -- --hex "DE AD BE EF"
//!   rtc-zig run ch01/01_buffer_viewer -- --base64 "SGVsbG8="
//!   rtc-zig run ch01/01_buffer_viewer -- --file README.md --to-base64

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const file = @import("../../common/file.zig");
const hex = @import("../../common/hex.zig");

/// Upstream limits the file reader to 100 KiB.
const default_limit: u32 = @intCast(file.default_limit);

/// Bytes decoded from one of the `run` inputs. Always owned by the caller.
const Input = struct {
    source: []const u8,
    bytes: []u8,

    fn deinit(self: Input, gpa: std.mem.Allocator) void {
        gpa.free(self.bytes);
    }
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;

    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const options: hex.DumpOptions = .{
        .style = if (args.flag(argv, "--list"))
            .list
        else if (args.flag(argv, "--raw"))
            .raw
        else
            .xxd,
        .width = try args.u32Value(argv, "--width", 16),
        .case = if (args.flag(argv, "--upper")) .upper else .lower,
    };

    const maybe_input = try load(ctx, argv);
    if (maybe_input == null) return;
    const input = maybe_input.?;
    defer input.deinit(ctx.gpa);

    try ctx.stdout.print("source: {s}\n", .{input.source});
    try ctx.stdout.print("bytes : {d}\n", .{input.bytes.len});

    if (args.flag(argv, "--to-base64")) {
        const encoded = try encodeBase64(ctx.gpa, input.bytes);
        defer ctx.gpa.free(encoded);
        try ctx.stdout.print("base64: {s}\n", .{encoded});
        return;
    }

    try hex.write(ctx.stdout, input.bytes, options);
}

/// Resolves the input flags. Returns null when a problem was already reported
/// on stdout, so `run` can simply stop.
fn load(ctx: Context, argv: []const []const u8) !?Input {
    if (args.value(argv, "--file")) |path| {
        const limit = try args.u32Value(argv, "--limit", default_limit);
        const bytes = readPrefix(ctx, path, limit) catch |err| {
            try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
            return null;
        };
        return .{ .source = path, .bytes = bytes };
    }

    if (args.value(argv, "--hex")) |text| {
        const bytes = try hex.decodeOrReport(ctx.stdout, ctx.gpa, text) orelse return null;
        return .{ .source = "hex argument", .bytes = bytes };
    }

    if (args.value(argv, "--base64")) |text| {
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(text) catch {
            try ctx.stdout.writeAll("Not Base64: length is not a multiple of 4, or padding is wrong\n");
            return null;
        };
        const bytes = try ctx.gpa.alloc(u8, decoded_len);
        std.base64.standard.Decoder.decode(bytes, text) catch |err| {
            ctx.gpa.free(bytes);
            try ctx.stdout.print("Not Base64: {s}\n", .{@errorName(err)});
            return null;
        };
        return .{ .source = "base64 argument", .bytes = bytes };
    }

    const count = try args.u32Value(argv, "--random", 100);
    const bytes = try ctx.gpa.alloc(u8, count);
    ctx.io.random(bytes);
    return .{ .source = "random bytes", .bytes = bytes };
}

/// Reads at most `limit` bytes from the start of `path`.
fn readPrefix(ctx: Context, path: []const u8, limit: u32) ![]u8 {
    return file.readPrefix(ctx.io, ctx.gpa, path, limit);
}

fn encodeBase64(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
    _ = std.base64.standard.Encoder.encode(out, data);
    return out;
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Buffer viewer: hex and ASCII dumps, hex/Base64 conversion.
        \\Reference: davidapp/rtcbook/ch01/01_BufferViewer, davidapp/rtcbook/Common/Base/DBuffer.cpp
        \\
        \\Usage:
        \\  rtc-zig run ch01/01_buffer_viewer [options]
        \\
        \\Input (default: 100 random bytes):
        \\  --file <path>      read the first --limit bytes of a file
        \\  --hex "<digits>"   decode hex text; whitespace between pairs is allowed
        \\  --base64 <text>    decode Base64 text
        \\  --random <n>       n random bytes (default 100)
        \\  --limit <n>        file bytes to read (default 102400)
        \\
        \\Output:
        \\  --list             space-separated hex, like DBuffer::ToHexList
        \\  --raw              one continuous hex run, like DBuffer::ToHexString
        \\  --width <n>        bytes per line (default 16)
        \\  --upper            uppercase hex digits (default lowercase, like xxd)
        \\  --to-base64        print Base64 instead of a dump
        \\
    );
}
