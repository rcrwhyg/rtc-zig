//! Conversion between packed RGB, YUY2 and I420.
//!
//! Reference: `davidapp/rtcbook/Common/Video/DVideoFormat.cpp`.
//!
//! What the reference does and what this module does instead:
//!
//!   * `RAWToI420` is a stub that returns a blank frame, so there was no
//!     behaviour to copy. The implementation here follows the row helpers in
//!     `DVideoColor.cpp` (`RAWToYRow`, `RAWToUVRow`), including their rounding.
//!   * `I420ToRAW` writes BGR with BMP row padding in top-down order, although
//!     `DPixelFmt::RAW` is documented as bottom-up. Rather than reproduce that
//!     contradiction, `i420ToRgb24` returns tightly packed RGB and
//!     `file/bmp.zig` handles flipping and padding when a file is written.
//!   * Every conversion allocates and returns a new `Frame`, because the
//!     destination has a different format and therefore a different size.
//!
//! Colour maths comes from `color.zig`, so results stay identical to the
//! reference matrices.

const std = @import("std");
const format = @import("format.zig");
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;
const color = @import("color.zig");

pub const Error = error{
    /// `i420ToRgb24` / `i420ToBgra` need a planar 4:2:0 source.
    NotI420,
    /// Width or height is zero.
    EmptyFrame,
    /// A packed 4:2:2 source must have an even width.
    OddWidth,
    /// `src_stride` is smaller than one row of pixels.
    StrideTooSmall,
    /// The source buffer does not contain the whole image.
    SourceTooSmall,
    // Propagated from `Frame.planes`; unreachable after the `i420` check, but
    // keeping them in the set avoids a bare `unreachable` for an invariant.
    NotPlanar,
    InterleavedChroma,
};

const InitError = Error || frame_mod.InitError;

/// Converts packed BGR24 (three bytes per pixel, `B` first, as BMP stores it)
/// into I420.
///
/// `src_stride` is bytes per row and may include padding. Chroma is the average
/// of each 2x2 block, rounding up like `AVGB`; blocks at an odd right or bottom
/// edge average only the pixels that exist.
pub fn bgr24ToI420(
    gpa: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    width: u32,
    height: u32,
) (InitError || std.mem.Allocator.Error)!Frame {
    return packedToI420(gpa, src, src_stride, width, height, bgr24_layout, false);
}

/// Converts packed BGRA (`B`, `G`, `R`, `A`, as Media Foundation's RGB32
/// produces) into I420. Alpha is ignored.
pub fn bgraToI420(
    gpa: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    width: u32,
    height: u32,
) (InitError || std.mem.Allocator.Error)!Frame {
    return packedToI420(gpa, src, src_stride, width, height, bgra_layout, false);
}

/// Same as `bgraToI420`, but the first source row is the bottom of the image.
/// Media Foundation reports this with a negative `MF_MT_DEFAULT_STRIDE`.
pub fn bgraToI420BottomUp(
    gpa: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    width: u32,
    height: u32,
) (InitError || std.mem.Allocator.Error)!Frame {
    return packedToI420(gpa, src, src_stride, width, height, bgra_layout, true);
}

const PixelLayout = struct {
    bytes: usize,
    b: usize,
    g: usize,
    r: usize,
};

const bgr24_layout: PixelLayout = .{ .bytes = 3, .b = 0, .g = 1, .r = 2 };
const bgra_layout: PixelLayout = .{ .bytes = 4, .b = 0, .g = 1, .r = 2 };

fn packedToI420(
    gpa: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    width: u32,
    height: u32,
    comptime layout: PixelLayout,
    bottom_up: bool,
) (InitError || std.mem.Allocator.Error)!Frame {
    if (width == 0 or height == 0) return error.EmptyFrame;
    if (src_stride < @as(usize, width) * layout.bytes) return error.StrideTooSmall;
    if (src.len < src_stride * height) return error.SourceTooSmall;

    var dst = try Frame.initBlank(gpa, width, height, .i420);
    errdefer dst.deinit();

    const planes = try dst.planesMut();
    const w: usize = width;
    const h: usize = height;

    var y: usize = 0;
    while (y < h) : (y += 1) {
        // `bottom_up` means the first row in memory is the last display row.
        const src_row = if (bottom_up) h - 1 - y else y;
        const row = src[src_row * src_stride ..];
        const out = planes.y.data[y * planes.y.stride ..];
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const pixel = row[x * layout.bytes ..][0..layout.bytes];
            out[x] = color.rgbToY(pixel[layout.r], pixel[layout.g], pixel[layout.b]);
        }
    }

    const chroma_w: usize = format.ceilHalf(width);
    const chroma_h: usize = format.ceilHalf(height);
    var cy: usize = 0;
    while (cy < chroma_h) : (cy += 1) {
        var cx: usize = 0;
        while (cx < chroma_w) : (cx += 1) {
            const uv = blockChroma(layout, src, src_stride, w, h, cx, cy, bottom_up);
            planes.u.data[cy * planes.u.stride + cx] = uv.u;
            planes.v.data[cy * planes.v.stride + cx] = uv.v;
        }
    }

    return dst;
}

/// Converts a packed YUY2 image (`Y0 U Y1 V` per four bytes) into I420.
pub fn yuy2ToI420(
    gpa: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    width: u32,
    height: u32,
) (InitError || std.mem.Allocator.Error)!Frame {
    if (width == 0 or height == 0) return error.EmptyFrame;
    if (width % 2 != 0) return error.OddWidth;
    if (src_stride < @as(usize, width) * 2) return error.StrideTooSmall;
    if (src.len < src_stride * height) return error.SourceTooSmall;

    var dst = try Frame.initBlank(gpa, width, height, .i420);
    errdefer dst.deinit();

    const planes = try dst.planesMut();
    const w: usize = width;
    const h: usize = height;

    var y: usize = 0;
    while (y < h) : (y += 1) {
        const row = src[y * src_stride ..];
        const luma_out = planes.y.data[y * planes.y.stride ..];

        var x: usize = 0;
        while (x < w) : (x += 1) {
            const group = row[(x / 2) * 4 ..][0..4];
            luma_out[x] = if (x % 2 == 0) group[0] else group[2];
        }

        // One chroma row per two luma rows; odd heights reuse the last one.
        if (y % 2 == 0) {
            const chroma_y = y / 2;
            const u_out = planes.u.data[chroma_y * planes.u.stride ..];
            const v_out = planes.v.data[chroma_y * planes.v.stride ..];

            var cx: usize = 0;
            while (cx < w / 2) : (cx += 1) {
                const group = row[cx * 4 ..][0..4];
                u_out[cx] = group[1];
                v_out[cx] = group[3];
            }
        }
    }

    return dst;
}

/// Converts I420 into tightly packed RGB (three bytes per pixel, `R` first).
pub fn i420ToRgb24(
    gpa: std.mem.Allocator,
    src: *const Frame,
) (InitError || std.mem.Allocator.Error)!Frame {
    if (src.pixel_format != .i420) return error.NotI420;

    var dst = try Frame.initBlank(gpa, src.width, src.height, .rgb24);
    errdefer dst.deinit();

    const s = try src.planes();
    const w: usize = src.width;
    const h: usize = src.height;

    var y: usize = 0;
    while (y < h) : (y += 1) {
        const luma_row = s.y.data[y * s.y.stride ..];
        const uv_row = (y / 2) * s.u.stride;
        const out = dst.storage[y * dst.line_size ..];

        var x: usize = 0;
        while (x < w) : (x += 1) {
            const uv_index = uv_row + x / 2;
            var bgr: [3]u8 = undefined;
            color.yuvToBgr(&bgr, .{
                .y = luma_row[x],
                .u = s.u.data[uv_index],
                .v = s.v.data[uv_index],
            }, .bt601_limited);

            out[x * 3] = bgr[2];
            out[x * 3 + 1] = bgr[1];
            out[x * 3 + 2] = bgr[0];
        }
    }

    return dst;
}

/// Converts I420 into BGRA with an opaque alpha, the byte order most Windows
/// renderers expect.
pub fn i420ToBgra(
    gpa: std.mem.Allocator,
    src: *const Frame,
) (InitError || std.mem.Allocator.Error)!Frame {
    if (src.pixel_format != .i420) return error.NotI420;

    var dst = try Frame.initBlank(gpa, src.width, src.height, .bgra);
    errdefer dst.deinit();

    const s = try src.planes();
    const w: usize = src.width;
    const h: usize = src.height;

    var y: usize = 0;
    while (y < h) : (y += 1) {
        const luma_row = s.y.data[y * s.y.stride ..];
        const uv_row = (y / 2) * s.u.stride;
        const out = dst.storage[y * dst.line_size ..];

        var x: usize = 0;
        while (x < w) : (x += 1) {
            const uv_index = uv_row + x / 2;
            var bgr: [3]u8 = undefined;
            color.yuvToBgr(&bgr, .{
                .y = luma_row[x],
                .u = s.u.data[uv_index],
                .v = s.v.data[uv_index],
            }, .bt601_limited);

            out[x * 4] = bgr[0];
            out[x * 4 + 1] = bgr[1];
            out[x * 4 + 2] = bgr[2];
            out[x * 4 + 3] = 255;
        }
    }

    return dst;
}

/// Converts YUY2 straight to packed RGB, without the intermediate I420 frame.
pub fn yuy2ToRgb24(
    gpa: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    width: u32,
    height: u32,
) (InitError || std.mem.Allocator.Error)!Frame {
    if (width == 0 or height == 0) return error.EmptyFrame;
    if (width % 2 != 0) return error.OddWidth;
    if (src_stride < @as(usize, width) * 2) return error.StrideTooSmall;
    if (src.len < src_stride * height) return error.SourceTooSmall;

    var dst = try Frame.initBlank(gpa, width, height, .rgb24);
    errdefer dst.deinit();

    const w: usize = width;
    const h: usize = height;

    var y: usize = 0;
    while (y < h) : (y += 1) {
        const row = src[y * src_stride ..];
        const out = dst.storage[y * dst.line_size ..];

        var x: usize = 0;
        while (x < w) : (x += 1) {
            const group = row[(x / 2) * 4 ..][0..4];
            var bgr: [3]u8 = undefined;
            color.yuvToBgr(&bgr, .{
                .y = if (x % 2 == 0) group[0] else group[2],
                .u = group[1],
                .v = group[3],
            }, .bt601_limited);

            out[x * 3] = bgr[2];
            out[x * 3 + 1] = bgr[1];
            out[x * 3 + 2] = bgr[0];
        }
    }

    return dst;
}

fn blockChroma(
    comptime layout: PixelLayout,
    src: []const u8,
    src_stride: usize,
    width: usize,
    height: usize,
    cx: usize,
    cy: usize,
    bottom_up: bool,
) color.Chroma {
    const x0 = cx * 2;
    const x1 = x0 + 1;
    const has_second_row = cy * 2 + 1 < height;
    const y0 = if (bottom_up) height - 1 - cy * 2 else cy * 2;
    const y1 = if (!has_second_row) y0 else if (bottom_up) y0 - 1 else y0 + 1;

    const p00 = readPixel(layout, src, src_stride, x0, y0);
    if (x1 < width and has_second_row) {
        // Full block: the same nested rounding as DRGB2YUV::RAWToUVRow.
        return color.rgbBlockToUv(
            .{ p00, readPixel(layout, src, src_stride, x1, y0) },
            .{ readPixel(layout, src, src_stride, x0, y1), readPixel(layout, src, src_stride, x1, y1) },
        );
    }

    // Edge block: average only the pixels that exist.
    var r: u32 = p00.r;
    var g: u32 = p00.g;
    var b: u32 = p00.b;
    var count: u32 = 1;

    if (x1 < width) {
        const extra = readPixel(layout, src, src_stride, x1, y0);
        r += extra.r;
        g += extra.g;
        b += extra.b;
        count += 1;
    }
    if (has_second_row) {
        const extra = readPixel(layout, src, src_stride, x0, y1);
        r += extra.r;
        g += extra.g;
        b += extra.b;
        count += 1;
        if (x1 < width) {
            const diagonal = readPixel(layout, src, src_stride, x1, y1);
            r += diagonal.r;
            g += diagonal.g;
            b += diagonal.b;
            count += 1;
        }
    }

    const avg_r: u8 = @intCast((r + count / 2) / count);
    const avg_g: u8 = @intCast((g + count / 2) / count);
    const avg_b: u8 = @intCast((b + count / 2) / count);
    return .{ .u = color.rgbToU(avg_r, avg_g, avg_b), .v = color.rgbToV(avg_r, avg_g, avg_b) };
}

fn readPixel(comptime layout: PixelLayout, src: []const u8, src_stride: usize, x: usize, y: usize) color.Rgb {
    const offset = y * src_stride + x * layout.bytes;
    return .{
        .b = src[offset + layout.b],
        .g = src[offset + layout.g],
        .r = src[offset + layout.r],
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// 2x2 BGR image: red, green / blue, white.
const mixed_bgr = [_]u8{
    0,   0, 255, 0,   255, 0,
    255, 0, 0,   255, 255, 255,
};

test "bgr24 to i420 converts luma per pixel and chroma per block" {
    const gpa = std.testing.allocator;
    var frame = try bgr24ToI420(gpa, &mixed_bgr, 6, 2, 2);
    defer frame.deinit();

    const planes = try frame.planes();
    // Luma: red 82, green 144 / blue 41, white 235.
    try std.testing.expectEqualSlices(u8, &.{ 82, 144, 41, 235 }, planes.y.data);
    // Chroma: the block averages to mid grey, so both stay at the midpoint.
    try std.testing.expectEqualSlices(u8, &.{128}, planes.u.data);
    try std.testing.expectEqualSlices(u8, &.{128}, planes.v.data);
}

test "a solid block keeps the source chroma" {
    const gpa = std.testing.allocator;
    // Four red pixels.
    const red = [_]u8{
        0, 0, 255, 0, 0, 255,
        0, 0, 255, 0, 0, 255,
    };
    var frame = try bgr24ToI420(gpa, &red, 6, 2, 2);
    defer frame.deinit();

    const planes = try frame.planes();
    const expected = color.rgbToYuv(.{ .r = 255, .g = 0, .b = 0 });
    try std.testing.expectEqualSlices(u8, &.{ expected.y, expected.y, expected.y, expected.y }, planes.y.data);
    try std.testing.expectEqualSlices(u8, &.{expected.u}, planes.u.data);
    try std.testing.expectEqualSlices(u8, &.{expected.v}, planes.v.data);
}

test "odd dimensions average only the pixels that exist" {
    const gpa = std.testing.allocator;
    // 3x3 solid black: luma 16 everywhere, chroma midpoint.
    const black: [27]u8 = @splat(0);
    var frame = try bgr24ToI420(gpa, &black, 9, 3, 3);
    defer frame.deinit();

    const planes = try frame.planes();
    try std.testing.expectEqual(@as(usize, 9), planes.y.data.len);
    try std.testing.expectEqual(@as(usize, 4), planes.u.data.len);
    for (planes.y.data) |value| try std.testing.expectEqual(@as(u8, 16), value);
    for (planes.u.data) |value| try std.testing.expectEqual(@as(u8, 128), value);
}

test "source stride may include padding" {
    const gpa = std.testing.allocator;
    // Two 2-pixel rows with 2 bytes of junk padding: stride 8, not 6.
    const padded = [_]u8{
        0, 0, 255, 0, 0, 255, 0xAA, 0xBB,
        0, 0, 255, 0, 0, 255, 0xCC, 0xDD,
    };
    var frame = try bgr24ToI420(gpa, &padded, 8, 2, 2);
    defer frame.deinit();

    const planes = try frame.planes();
    for (planes.y.data) |value| try std.testing.expectEqual(@as(u8, 82), value);
}

test "i420 to rgb24 round trips a solid colour" {
    const gpa = std.testing.allocator;

    var source = try Frame.initBlank(gpa, 2, 2, .i420);
    defer source.deinit();
    {
        const planes = try source.planesMut();
        const yuv = color.rgbToYuv(.{ .r = 255, .g = 0, .b = 0 });
        @memset(planes.y.data, yuv.y);
        @memset(planes.u.data, yuv.u);
        @memset(planes.v.data, yuv.v);
    }

    var rgb = try i420ToRgb24(gpa, &source);
    defer rgb.deinit();

    try std.testing.expectEqual(@as(usize, 2 * 2 * 3), rgb.byteSize());
    // Red survives the round trip within a couple of levels.
    try std.testing.expect(rgb.bytes()[0] > 250); // R
    try std.testing.expect(rgb.bytes()[1] < 5); // G
    try std.testing.expect(rgb.bytes()[2] < 5); // B

    for (0..4) |i| {
        try std.testing.expectEqual(rgb.bytes()[0], rgb.bytes()[i * 3]);
    }
}

test "i420 to bgra sets an opaque alpha" {
    const gpa = std.testing.allocator;

    var source = try Frame.initBlank(gpa, 2, 1, .i420);
    defer source.deinit();
    {
        const planes = try source.planesMut();
        @memset(planes.y.data, 16); // black
        @memset(planes.u.data, 128);
        @memset(planes.v.data, 128);
    }

    var bgra = try i420ToBgra(gpa, &source);
    defer bgra.deinit();

    try std.testing.expectEqual(@as(usize, 2 * 4), bgra.byteSize());
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 0, 0, 0, 255 }, bgra.bytes());
}

test "yuy2 to i420 shares chroma between pixel pairs" {
    const gpa = std.testing.allocator;
    // One row, four pixels: two groups of (Y0, U, Y1, V).
    const yuy2 = [_]u8{
        82, 90, 82, 239, // red, red
        16, 128, 235, 128, // black, white
    };

    var frame = try yuy2ToI420(gpa, &yuy2, 8, 4, 1);
    defer frame.deinit();

    const planes = try frame.planes();
    try std.testing.expectEqualSlices(u8, &.{ 82, 82, 16, 235 }, planes.y.data);
    // 4x1 chroma is 2x1.
    try std.testing.expectEqualSlices(u8, &.{ 90, 128 }, planes.u.data);
    try std.testing.expectEqualSlices(u8, &.{ 239, 128 }, planes.v.data);
}

test "yuy2 to rgb24 matches the i420 path" {
    const gpa = std.testing.allocator;
    const yuy2 = [_]u8{
        82, 90,  82,  239,
        16, 128, 235, 128,
    };

    var direct = try yuy2ToRgb24(gpa, &yuy2, 8, 4, 1);
    defer direct.deinit();

    var via_i420 = try yuy2ToI420(gpa, &yuy2, 8, 4, 1);
    defer via_i420.deinit();
    var indirect = try i420ToRgb24(gpa, &via_i420);
    defer indirect.deinit();

    try std.testing.expectEqualSlices(u8, indirect.bytes(), direct.bytes());
}

test "invalid inputs are rejected" {
    const gpa = std.testing.allocator;

    try std.testing.expectError(error.EmptyFrame, bgr24ToI420(gpa, &.{}, 0, 0, 2));
    try std.testing.expectError(error.StrideTooSmall, bgr24ToI420(gpa, &mixed_bgr, 5, 2, 2));
    try std.testing.expectError(error.SourceTooSmall, bgr24ToI420(gpa, mixed_bgr[0..8], 6, 2, 2));

    try std.testing.expectError(error.OddWidth, yuy2ToI420(gpa, &.{}, 6, 3, 1));
    try std.testing.expectError(error.OddWidth, yuy2ToRgb24(gpa, &.{}, 6, 3, 1));

    var rgb = try Frame.initBlank(gpa, 2, 2, .rgb24);
    defer rgb.deinit();
    try std.testing.expectError(error.NotI420, i420ToRgb24(gpa, &rgb));
    try std.testing.expectError(error.NotI420, i420ToBgra(gpa, &rgb));
}

/// The same 2x2 image as `mixed_bgr`, with an added alpha byte.
const mixed_bgra = [_]u8{
    0,   0, 255, 255, 0,   255, 0,   255,
    255, 0, 0,   255, 255, 255, 255, 255,
};

test "bgra to i420 ignores alpha and matches the bgr24 path" {
    const gpa = std.testing.allocator;

    var from_bgr = try bgr24ToI420(gpa, &mixed_bgr, 6, 2, 2);
    defer from_bgr.deinit();
    var from_bgra = try bgraToI420(gpa, &mixed_bgra, 8, 2, 2);
    defer from_bgra.deinit();

    try std.testing.expectEqualSlices(u8, from_bgr.bytes(), from_bgra.bytes());

    // Alpha is not allowed to change the result.
    var alpha_zero = mixed_bgra;
    alpha_zero[3] = 0;
    alpha_zero[7] = 0x7F;
    var changed = try bgraToI420(gpa, &alpha_zero, 8, 2, 2);
    defer changed.deinit();
    try std.testing.expectEqualSlices(u8, from_bgra.bytes(), changed.bytes());
}

test "bottom-up bgra matches top-down bgr24" {
    const gpa = std.testing.allocator;

    var top_down = try bgr24ToI420(gpa, &mixed_bgr, 6, 2, 2);
    defer top_down.deinit();

    // Rows swapped: the first row in memory is the last display row.
    const flipped = [_]u8{
        255, 0, 0,   255, 255, 255, 255, 255,
        0,   0, 255, 255, 0,   255, 0,   255,
    };
    var bottom_up = try bgraToI420BottomUp(gpa, &flipped, 8, 2, 2);
    defer bottom_up.deinit();

    try std.testing.expectEqualSlices(u8, top_down.bytes(), bottom_up.bytes());
}

test "bgra rejects short buffers" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.StrideTooSmall, bgraToI420(gpa, &mixed_bgra, 7, 2, 2));
    try std.testing.expectError(error.SourceTooSmall, bgraToI420(gpa, mixed_bgra[0..12], 8, 2, 2));
}
