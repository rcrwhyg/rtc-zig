//! Deflate / zlib / gzip round trip (book ch06 / 6.1).
//!
//! Wraps `std.compress.flate` and measures the container overhead and
//! compression ratio. The compressed bytes are not expected to match zlib byte
//! for byte; the lesson verifies compatibility by decompressing its own output
//! and, in the tests, by decompressing Python's zlib/gzip files.
//!
//!   rtc-zig run ch06/01_deflate
//!   rtc-zig run ch06/01_deflate -- --container gzip --level best
//!   rtc-zig run ch06/01_deflate -- --file README.md --out README.zlib
//!   rtc-zig run ch06/01_deflate -- --decompress --file README.zlib --out README.txt

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const deflate = @import("../../codec/deflate.zig");

const max_bytes: usize = 256 * 1024 * 1024;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const container = parseContainer(args.value(argv, "--container") orelse "zlib") orelse {
        try ctx.stdout.writeAll("--container must be raw, zlib or gzip\n");
        return;
    };
    const level = parseLevel(args.value(argv, "--level") orelse "default") orelse {
        try ctx.stdout.writeAll("--level must be fastest, default or best\n");
        return;
    };
    const out_path = args.value(argv, "--out");
    const decompress_mode = args.flag(argv, "--decompress");
    const generated_size = try args.u32Value(argv, "--size", 64 * 1024);
    if (generated_size == 0) {
        try ctx.stdout.writeAll("--size must be greater than zero\n");
        return;
    }

    if (decompress_mode) {
        const path = args.value(argv, "--file") orelse {
            try ctx.stdout.writeAll("--decompress needs --file <compressed>\n");
            return;
        };
        const compressed = readFile(ctx, path) catch |err| {
            try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
            return;
        };
        defer ctx.gpa.free(compressed);

        const plain = deflate.decompress(ctx.gpa, compressed, container) catch |err| {
            try ctx.stdout.print("cannot decompress: {s}\n", .{@errorName(err)});
            return;
        };
        defer ctx.gpa.free(plain);

        try ctx.stdout.print("input   : {s} ({d} bytes, {s})\n", .{
            path,
            compressed.len,
            @tagName(container),
        });
        try ctx.stdout.print("output  : {d} bytes\n", .{plain.len});
        try printPreview(ctx, plain);
        if (out_path) |out| {
            try writeFile(ctx, out, plain);
        }
        return;
    }

    const input = if (args.value(argv, "--file")) |path| blk: {
        const data = readFile(ctx, path) catch |err| {
            try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
            return;
        };
        break :blk data;
    } else try generateText(ctx.gpa, generated_size);
    defer ctx.gpa.free(input);

    const compressed = deflate.compress(ctx.gpa, input, container, level) catch |err| {
        try ctx.stdout.print("cannot compress: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(compressed);

    const restored = deflate.decompress(ctx.gpa, compressed, container) catch |err| {
        try ctx.stdout.print("cannot decompress the result: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(restored);

    const ratio = 100.0 * @as(f64, @floatFromInt(compressed.len)) /
        @as(f64, @floatFromInt(input.len));
    const saved = 100.0 - ratio;

    try ctx.stdout.print("input     : {d} bytes\n", .{input.len});
    try ctx.stdout.print("container : {s}, header {d} + footer {d} bytes\n", .{
        @tagName(container),
        container.headerSize(),
        container.footerSize(),
    });
    try ctx.stdout.print("level     : {s}\n", .{@tagName(level)});
    try ctx.stdout.print("output    : {d} bytes ({d:.2}%, saved {d:.1}%)\n", .{
        compressed.len,
        ratio,
        saved,
    });
    try ctx.stdout.writeAll("prefix    :");
    const prefix_end = @min(compressed.len, 8);
    for (compressed[0..prefix_end]) |byte| {
        try ctx.stdout.print(" {x:0>2}", .{byte});
    }
    try ctx.stdout.writeByte('\n');
    try ctx.stdout.print("roundtrip : {s} ({d} bytes)\n", .{
        if (std.mem.eql(u8, input, restored)) "OK" else "MISMATCH",
        restored.len,
    });

    if (out_path) |out| {
        try writeFile(ctx, out, compressed);
    }
}

fn parseContainer(text: []const u8) ?deflate.Container {
    if (std.mem.eql(u8, text, "raw")) return .raw;
    if (std.mem.eql(u8, text, "zlib")) return .zlib;
    if (std.mem.eql(u8, text, "gzip")) return .gzip;
    return null;
}

fn parseLevel(text: []const u8) ?deflate.Level {
    if (std.mem.eql(u8, text, "fastest")) return .fastest;
    if (std.mem.eql(u8, text, "default")) return .default;
    if (std.mem.eql(u8, text, "best")) return .best;
    return null;
}

fn readFile(ctx: Context, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(max_bytes));
}

fn writeFile(ctx: Context, path: []const u8, data: []const u8) !void {
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err| {
        try ctx.stdout.print("cannot write '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };
    try ctx.stdout.print("wrote     : {s} ({d} bytes)\n", .{ path, data.len });
}

fn generateText(gpa: std.mem.Allocator, minimum: usize) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);

    var line: [160]u8 = undefined;
    var index: usize = 0;
    while (list.items.len < minimum) : (index += 1) {
        const text = try std.fmt.bufPrint(
            &line,
            "line {d}: the quick brown fox jumps over the lazy dog; deflate should find this repeat.\n",
            .{index},
        );
        try list.appendSlice(gpa, text);
    }
    return list.toOwnedSlice(gpa);
}

fn printPreview(ctx: Context, plain: []const u8) !void {
    const preview_end = @min(plain.len, 48);
    var printable = true;
    for (plain[0..preview_end]) |byte| {
        if (byte < 0x20 and byte != '\n' and byte != '\t') printable = false;
    }
    if (!printable) return;

    try ctx.stdout.writeAll("preview : ");
    for (plain[0..preview_end]) |byte| {
        if (byte == '\n') break;
        try ctx.stdout.writeByte(byte);
    }
    try ctx.stdout.writeByte('\n');
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Compress or decompress with Deflate, zlib or gzip.
        \\
        \\Usage:
        \\  rtc-zig run ch06/01_deflate [options]
        \\
        \\Options:
        \\  --file <path>        Input file (default: generated 64 KiB of text)
        \\  --container <name>   raw, zlib or gzip (default: zlib)
        \\  --level <name>       fastest, default or best (default: default)
        \\  --size <n>           Generated text size when --file is absent (default: 65536)
        \\  --out <path>         Write the compressed result
        \\  --decompress         Treat --file as compressed and decompress it
        \\
    );
}
