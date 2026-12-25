//! Bitmap viewer lesson (book ch02 / 2.1.3; upstream `ch02/01_BitmapViewer`).
//!
//! The C++ sample loads a BMP and blits it into a window. With no window and
//! no GUI dependency, this lesson keeps the interesting half: parse the file,
//! prove the geometry, and make the pixels visible — as an ASCII preview and,
//! optionally, as a PPM file that any image viewer can open.
//!
//! Both outputs are derived from the same parser, so a wrong row order or a
//! missed row pad shows up immediately.
//!
//! Run:
//!   rtc-zig run ch02/01_bitmap_viewer
//!   rtc-zig run ch02/01_bitmap_viewer -- --file testdata/rtcbook/Data/Image/24bit.bmp
//!   rtc-zig run ch02/01_bitmap_viewer -- --width 80 --no-preview --ppm /tmp/out.ppm

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const color = @import("../../video/color.zig");
const convert = @import("../../video/convert.zig");
const bmp = @import("../../file/bmp.zig");

/// Refuse anything larger than this instead of trying to read it.
const max_bytes: usize = 64 * 1024 * 1024;

const default_path = "testdata/rtcbook/Data/Image/24bit.bmp";

/// Darkest to brightest. Ten levels keeps the ramp readable in any monospace
/// font, and every character is ASCII.
const ramp = " .:-=+*#%@";

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const path = args.value(argv, "--file") orelse default_path;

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

    const info = bmp.parse(data) catch |err| {
        try ctx.stdout.print("not a supported BMP: {s}\n", .{@errorName(err)});
        return;
    };

    try writeInfo(ctx.stdout, path, data, info);

    if (args.value(argv, "--ppm")) |out_path| {
        try writePpm(ctx, out_path, data, info);
        try ctx.stdout.print("\nwrote {s} (P6, {d}x{d})\n", .{ out_path, info.width, info.height });
    }

    if (!args.flag(argv, "--no-preview")) {
        const columns = try args.u32Value(argv, "--width", 48);
        try writePreview(ctx.stdout, data, info, columns);
    }

    if (args.flag(argv, "--roundtrip")) try writeRoundTrip(ctx, data, info);
}

fn writeInfo(writer: *std.Io.Writer, path: []const u8, data: []const u8, info: bmp.Info) !void {
    const bytes_per_pixel: usize = info.bit_count / 8;
    const used = @as(usize, info.width) * bytes_per_pixel;
    const padding = info.stride - used;

    try writer.print("file      : {s}\n", .{path});
    try writer.print("size      : {d} bytes\n", .{data.len});
    try writer.print("format    : BM {d}x{d}, {d} bpp, {s}\n", .{
        info.width,
        info.height,
        info.bit_count,
        @tagName(info.compression),
    });
    try writer.print("rows      : {d} bytes each = {d} used + {d} padding\n", .{
        info.stride,
        used,
        padding,
    });
    try writer.print("pixels    : {d} bytes at offset {d}\n", .{ info.pixel_bytes, info.pixel_offset });
    try writer.print("order     : {s}\n", .{if (info.top_down) "top-down" else "bottom-up"});

    if (info.declared_file_size != data.len) {
        try writer.print("note      : header declares {d} bytes, file is {d}\n", .{
            info.declared_file_size,
            data.len,
        });
    }

    // Four corners, so an inverted row order is visible without squinting at
    // the preview.
    const corners = [_]struct { label: []const u8, x: u32, y: u32 }{
        .{ .label = "top-left", .x = 0, .y = 0 },
        .{ .label = "top-right", .x = info.width - 1, .y = 0 },
        .{ .label = "bottom-left", .x = 0, .y = info.height - 1 },
        .{ .label = "bottom-right", .x = info.width - 1, .y = info.height - 1 },
    };
    for (corners) |corner| {
        const pixel = bmp.pixelAt(info, data, corner.x, corner.y) orelse continue;
        try writer.print("corner    : {s:<13} #{X:0>2}{X:0>2}{X:0>2}\n", .{
            corner.label,
            pixel.r,
            pixel.g,
            pixel.b,
        });
    }
}

fn writePpm(ctx: Context, out_path: []const u8, data: []const u8, info: bmp.Info) !void {
    const header = try std.fmt.allocPrint(ctx.gpa, "P6\n{d} {d}\n255\n", .{ info.width, info.height });
    defer ctx.gpa.free(header);

    const rgb_len = @as(usize, info.width) * info.height * 3;
    const out = try ctx.gpa.alloc(u8, header.len + rgb_len);
    defer ctx.gpa.free(out);

    @memcpy(out[0..header.len], header);

    var y: u32 = 0;
    while (y < info.height) : (y += 1) {
        var x: u32 = 0;
        while (x < info.width) : (x += 1) {
            const pixel = bmp.pixelAt(info, data, x, y).?;
            const offset = header.len + (@as(usize, y) * info.width + x) * 3;
            out[offset] = pixel.r;
            out[offset + 1] = pixel.g;
            out[offset + 2] = pixel.b;
        }
    }

    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out_path, .data = out });
}

/// Renders a luminance preview downsampled to `columns` characters. Two rows of
/// characters per block keeps the aspect ratio roughly correct in a terminal.
fn writePreview(writer: *std.Io.Writer, data: []const u8, info: bmp.Info, columns: u32) !void {
    const cols: u32 = @max(columns, 1);
    const rows: u32 = @max(1, info.height * cols / info.width / 2);

    try writer.print("\npreview ({d}x{d} from {d}x{d}, luminance):\n", .{
        cols,
        rows,
        info.width,
        info.height,
    });

    // Bound the work per cell for very large images.
    const block_w = @max(info.width / cols, 1);
    const step = @max(block_w / 8, 1);

    var row: u32 = 0;
    while (row < rows) : (row += 1) {
        const y0 = row * info.height / rows;
        const y1 = @min(info.height, @max(y0 + 1, (row + 1) * info.height / rows));

        var column: u32 = 0;
        while (column < cols) : (column += 1) {
            const x0 = column * info.width / cols;
            const x1 = @min(info.width, @max(x0 + 1, (column + 1) * info.width / cols));

            var total: u64 = 0;
            var count: u64 = 0;
            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += step) {
                    const pixel = bmp.pixelAt(info, data, x, y) orelse continue;
                    total += color.rgbToY(pixel.r, pixel.g, pixel.b);
                    count += 1;
                }
            }

            const average: u8 = if (count == 0) 0 else @intCast(total / count);
            const level = @as(usize, average) * (ramp.len - 1) / 255;
            try writer.writeByte(ramp[level]);
        }
        try writer.writeByte('\n');
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Bitmap viewer: parse a BMP and render it without a window.
        \\Reference: davidapp/rtcbook/ch02/01_BitmapViewer, davidapp/rtcbook/Common/File/DBmpFile.cpp
        \\
        \\Usage:
        \\  rtc-zig run ch02/01_bitmap_viewer [options]
        \\
        \\Input:
        \\  --file <path>      BMP to read (default: testdata/rtcbook/Data/Image/24bit.bmp)
        \\
        \\Output:
        \\  --width <n>        preview columns (default 48)
        \\  --no-preview       print the header only
        \\  --ppm <path>       also write a binary PPM that any viewer can open
        \\  --roundtrip        convert to I420 and back, report the error
        \\
        \\Supported: 24 and 32 bits per pixel, BI_RGB, bottom-up or top-down.
        \\
    );
}

/// BMP -> BGR24 -> I420 -> RGB24, compared against the original pixels.
/// The chroma subsampling is lossy, so this prints how much rather than
/// asserting zero.
fn writeRoundTrip(ctx: Context, data: []const u8, info: bmp.Info) !void {
    const w: usize = info.width;
    const h: usize = info.height;

    const bgr = try ctx.gpa.alloc(u8, w * h * 3);
    defer ctx.gpa.free(bgr);

    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const pixel = bmp.pixelAt(info, data, @intCast(x), @intCast(y)) orelse continue;
            const offset = (y * w + x) * 3;
            bgr[offset] = pixel.b;
            bgr[offset + 1] = pixel.g;
            bgr[offset + 2] = pixel.r;
        }
    }

    var planar = try convert.bgr24ToI420(ctx.gpa, bgr, w * 3, info.width, info.height);
    defer planar.deinit();

    var restored = try convert.i420ToRgb24(ctx.gpa, &planar);
    defer restored.deinit();

    var max_error: u32 = 0;
    var total: u64 = 0;
    var samples: u64 = 0;

    y = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const original = bmp.pixelAt(info, data, @intCast(x), @intCast(y)) orelse continue;
            const offset = (y * w + x) * 3;
            const channels = [3]struct { a: u8, b: u8 }{
                .{ .a = original.r, .b = restored.bytes()[offset] },
                .{ .a = original.g, .b = restored.bytes()[offset + 1] },
                .{ .a = original.b, .b = restored.bytes()[offset + 2] },
            };
            for (channels) |pair| {
                const difference = if (pair.a > pair.b) pair.a - pair.b else pair.b - pair.a;
                max_error = @max(max_error, difference);
                total += difference;
                samples += 1;
            }
        }
    }

    const mean = if (samples == 0) 0.0 else @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(samples));
    try ctx.stdout.print("\nroundtrip : BMP -> BGR24 -> I420 -> RGB24\n", .{});
    try ctx.stdout.print("i420 size : {d} bytes (vs {d} for RGB24, {d:.1}%)\n", .{
        planar.byteSize(),
        w * h * 3,
        100.0 * @as(f64, @floatFromInt(planar.byteSize())) /
            @as(f64, @floatFromInt(w * h * 3)),
    });
    try ctx.stdout.print("error     : mean {d:.2}, max {d} (out of 255)\n", .{ mean, max_error });
}
