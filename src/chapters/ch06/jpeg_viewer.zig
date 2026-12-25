//! Baseline JPEG viewer (book ch06 / 6.2).
//!
//! Decodes a baseline JPEG to RGB24, prints its average colour and a small
//! ASCII preview, and writes a PPM so an external viewer can check the result.
//!
//!   rtc-zig run ch06/02_jpeg_viewer
//!   rtc-zig run ch06/02_jpeg_viewer -- --file testdata/jpeg/red_16x16_420.jpg
//!   rtc-zig run ch06/02_jpeg_viewer -- --out jpeg.ppm

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const jpeg = @import("../../file/jpeg.zig");
const ppm = @import("../../video/ppm.zig");

const default_path = "testdata/jpeg/testsrc_32x32_444.jpg";
const max_bytes: usize = 64 * 1024 * 1024;
const ascii_levels = " .:-=+*#%@";

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const path = args.value(argv, "--file") orelse default_path;
    const out_path = args.value(argv, "--out") orelse "jpeg.ppm";
    const columns = try args.u32Value(argv, "--columns", 40);

    if (columns == 0) {
        try ctx.stdout.writeAll("--columns must be greater than zero\n");
        return;
    }

    const data = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        path,
        ctx.gpa,
        .limited(max_bytes),
    ) catch |err| {
        try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };
    defer ctx.gpa.free(data);

    var image = jpeg.decode(ctx.gpa, data) catch |err| {
        try ctx.stdout.print("not a decodable baseline JPEG: {s}\n", .{@errorName(err)});
        return;
    };
    defer image.deinit();

    var sums: [3]u64 = .{ 0, 0, 0 };
    var min: [3]u8 = .{ 255, 255, 255 };
    var max: [3]u8 = .{ 0, 0, 0 };
    var index: usize = 0;
    while (index < image.pixels.len) : (index += 3) {
        for (0..3) |channel| {
            const value = image.pixels[index + channel];
            sums[channel] += value;
            min[channel] = @min(min[channel], value);
            max[channel] = @max(max[channel], value);
        }
    }
    const count: u64 = @intCast(image.pixels.len / 3);

    try ctx.stdout.print("file    : {s} ({d} bytes)\n", .{ path, data.len });
    try ctx.stdout.print("image   : {d}x{d}, RGB24 {d} bytes\n", .{
        image.width,
        image.height,
        image.pixels.len,
    });
    try ctx.stdout.print("average : R {d:.1} G {d:.1} B {d:.1}\n", .{
        @as(f64, @floatFromInt(sums[0])) / @as(f64, @floatFromInt(count)),
        @as(f64, @floatFromInt(sums[1])) / @as(f64, @floatFromInt(count)),
        @as(f64, @floatFromInt(sums[2])) / @as(f64, @floatFromInt(count)),
    });
    try ctx.stdout.print("range   : R {d}..{d} G {d}..{d} B {d}..{d}\n", .{
        min[0], max[0], min[1], max[1], min[2], max[2],
    });

    try ctx.stdout.writeAll("\nASCII preview (luma):\n");
    try writeAsciiPreview(ctx, &image, columns);

    ppm.writeRgb24(ctx.io, ctx.gpa, out_path, image.width, image.height, image.pixels) catch |err| {
        try ctx.stdout.print("\ncannot write {s}: {s}\n", .{ out_path, @errorName(err) });
        return;
    };
    try ctx.stdout.print("\nwrote   : {s}\n", .{out_path});
}

fn writeAsciiPreview(ctx: Context, image: *const jpeg.Image, requested_columns: u32) !void {
    const width: usize = image.width;
    const height: usize = image.height;
    const columns: usize = @min(@as(usize, requested_columns), width);
    if (columns == 0) return;

    // Character cells are about twice as tall as they are wide.
    const rows = @max(@as(usize, 1), height * columns / (width * 2));

    var row: usize = 0;
    while (row < rows) : (row += 1) {
        const source_y = row * height / rows;
        var column: usize = 0;
        while (column < columns) : (column += 1) {
            const source_x = column * width / columns;
            const offset = (source_y * width + source_x) * 3;
            const luma = (@as(u32, image.pixels[offset]) * 77 +
                @as(u32, image.pixels[offset + 1]) * 150 +
                @as(u32, image.pixels[offset + 2]) * 29) >> 8;
            const last: u32 = ascii_levels.len - 1;
            const level: usize = @intCast(@min(luma * last / 255, last));
            try ctx.stdout.writeByte(ascii_levels[level]);
        }
        try ctx.stdout.writeByte('\n');
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Decode a baseline JPEG and print its colour statistics.
        \\
        \\Usage:
        \\  rtc-zig run ch06/02_jpeg_viewer [options]
        \\
        \\Options:
        \\  --file <path>      JPEG to decode (default: testdata/jpeg/testsrc_32x32_444.jpg)
        \\  --out <path>       PPM output (default: jpeg.ppm)
        \\  --columns <n>      ASCII preview width (default: 40)
        \\
    );
}
