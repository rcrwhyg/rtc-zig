//! I420 geometry operations: copy, crop, rotate, mirror and point scaling.
//!
//! Reference: `davidapp/rtcbook/Common/Video/DVideoI420.cpp`, which is a ~1500 line
//! port of libyuv with SIMD row kernels and four filter modes. The semantics
//! are kept; the kernels are not. Plain loops first, vectorisation later, per
//! `doc/rtcbook/chapter-map.md`.
//!
//! Two deliberate differences:
//!
//!   * Upstream `Crop` is a stub that returns a blank frame, so there is no
//!     reference behaviour to match. The implementation here is the obvious
//!     one, with bounds and chroma-alignment checks.
//!   * All functions take an explicit destination frame instead of returning
//!     one. Allocation is visible, and a pipeline can reuse buffers.

const std = @import("std");
const format = @import("format.zig");
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;

pub const Error = error{
    /// Source or destination is not `i420`.
    NotI420,
    /// Destination dimensions differ from what the operation produces.
    SizeMismatch,
    /// Source and destination share storage.
    Aliasing,
    /// Crop rectangle extends past the source.
    RectOutOfBounds,
    /// Crop rectangle is empty, or has an odd origin or size.
    InvalidRect,
    // Propagated from `Frame.planes`. Unreachable after the `i420` check, but
    // keeping them in the set avoids a bare `unreachable` for an invariant.
    NotPlanar,
    InterleavedChroma,
};

fn requireI420(frame: *const Frame) Error!void {
    if (frame.pixel_format != .i420) return error.NotI420;
}

fn requireDims(frame: *const Frame, width: u32, height: u32) Error!void {
    if (frame.width != width or frame.height != height) return error.SizeMismatch;
}

fn sameStorage(a: *const Frame, b: *const Frame) bool {
    return a.storage.ptr == b.storage.ptr;
}

/// Copies `src` into `dst`, which must have the same dimensions.
pub fn copyFrame(src: *const Frame, dst: *Frame) Error!void {
    try requireI420(src);
    try requireI420(dst);
    try requireDims(dst, src.width, src.height);
    if (sameStorage(src, dst)) return error.Aliasing;

    const s = try src.planes();
    const d = try dst.planesMut();

    copyPlane(s.y.data, s.y.stride, d.y.data, d.y.stride, src.width, src.height);
    copyChroma(s, d, src.width, src.height);

    dst.pts = src.pts;
    dst.rotation = src.rotation;
}

/// Copies the rectangle `rect` out of `src` into `dst`.
///
/// `rect` must lie inside the source and have an even origin and even size:
/// with 4:2:0 chroma, an odd offset would select a chroma sample that belongs
/// half to the neighbouring pixels.
pub fn crop(src: *const Frame, dst: *Frame, rect: format.Rect) Error!void {
    try requireI420(src);
    try requireI420(dst);
    if (sameStorage(src, dst)) return error.Aliasing;

    const src_w: i32 = @intCast(src.width);
    const src_h: i32 = @intCast(src.height);
    if (rect.left < 0 or rect.top < 0 or rect.right > src_w or rect.bottom > src_h) {
        return error.RectOutOfBounds;
    }

    const rect_w = rect.width();
    const rect_h = rect.height();
    if (rect_w <= 0 or rect_h <= 0) return error.InvalidRect;
    if ((rect.left & 1) != 0 or (rect.top & 1) != 0 or (rect_w & 1) != 0 or (rect_h & 1) != 0) {
        return error.InvalidRect;
    }

    try requireDims(dst, @intCast(rect_w), @intCast(rect_h));

    const s = try src.planes();
    const d = try dst.planesMut();

    const left: usize = @intCast(rect.left);
    const top: usize = @intCast(rect.top);
    const width: usize = @intCast(rect_w);
    const height: usize = @intCast(rect_h);

    cropPlane(s.y.data, s.y.stride, d.y.data, d.y.stride, left, top, width, height);
    cropPlane(s.u.data, s.u.stride, d.u.data, d.u.stride, left / 2, top / 2, width / 2, height / 2);
    cropPlane(s.v.data, s.v.stride, d.v.data, d.v.stride, left / 2, top / 2, width / 2, height / 2);

    dst.pts = src.pts;
}

/// Rotates clockwise. Destination dimensions swap for 90 and 270 degrees.
pub fn rotate(src: *const Frame, dst: *Frame, rotation: format.Rotation) Error!void {
    try requireI420(src);
    try requireI420(dst);
    if (sameStorage(src, dst)) return error.Aliasing;

    const expected_w = if (rotation.swapsDimensions()) src.height else src.width;
    const expected_h = if (rotation.swapsDimensions()) src.width else src.height;
    try requireDims(dst, expected_w, expected_h);

    const s = try src.planes();
    const d = try dst.planesMut();

    const luma_w: usize = src.width;
    const luma_h: usize = src.height;
    rotatePlane(s.y.data, s.y.stride, d.y.data, d.y.stride, luma_w, luma_h, rotation);

    const chroma_w: usize = format.ceilHalf(src.width);
    const chroma_h: usize = format.ceilHalf(src.height);
    rotatePlane(s.u.data, s.u.stride, d.u.data, d.u.stride, chroma_w, chroma_h, rotation);
    rotatePlane(s.v.data, s.v.stride, d.v.data, d.v.stride, chroma_w, chroma_h, rotation);

    dst.pts = src.pts;
    // The stored rotation describes what remains to be applied for display, so
    // a rotate operation replaces it rather than accumulating.
    dst.rotation = .none;
}

/// Flips horizontally (left to right).
pub fn mirrorHorizontal(src: *const Frame, dst: *Frame) Error!void {
    try requireI420(src);
    try requireI420(dst);
    try requireDims(dst, src.width, src.height);
    if (sameStorage(src, dst)) return error.Aliasing;

    const s = try src.planes();
    const d = try dst.planesMut();

    mirrorPlane(s.y.data, s.y.stride, d.y.data, d.y.stride, src.width, src.height);
    mirrorPlane(
        s.u.data,
        s.u.stride,
        d.u.data,
        d.u.stride,
        format.ceilHalf(src.width),
        format.ceilHalf(src.height),
    );
    mirrorPlane(
        s.v.data,
        s.v.stride,
        d.v.data,
        d.v.stride,
        format.ceilHalf(src.width),
        format.ceilHalf(src.height),
    );

    dst.pts = src.pts;
    dst.rotation = src.rotation;
}

/// Nearest-neighbour scaling into a destination of any non-zero size.
///
/// Point sampling is the `kFilterNone` case of the reference. Bilinear and box
/// filters are an optimisation to add once there is a benchmark to justify it.
pub fn scalePoint(src: *const Frame, dst: *Frame) Error!void {
    try requireI420(src);
    try requireI420(dst);
    if (sameStorage(src, dst)) return error.Aliasing;
    if (dst.width == 0 or dst.height == 0) return error.SizeMismatch;

    const s = try src.planes();
    const d = try dst.planesMut();

    scalePlanePoint(s.y.data, s.y.stride, d.y.data, d.y.stride, src.width, src.height, dst.width, dst.height);
    scalePlanePoint(
        s.u.data,
        s.u.stride,
        d.u.data,
        d.u.stride,
        format.ceilHalf(src.width),
        format.ceilHalf(src.height),
        format.ceilHalf(dst.width),
        format.ceilHalf(dst.height),
    );
    scalePlanePoint(
        s.v.data,
        s.v.stride,
        d.v.data,
        d.v.stride,
        format.ceilHalf(src.width),
        format.ceilHalf(src.height),
        format.ceilHalf(dst.width),
        format.ceilHalf(dst.height),
    );

    dst.pts = src.pts;
    dst.rotation = src.rotation;
}

// ---------------------------------------------------------------------------
// Plane kernels
// ---------------------------------------------------------------------------

fn copyChroma(s: frame_mod.ConstPlanes, d: frame_mod.Planes, width: u32, height: u32) void {
    const chroma_w = format.ceilHalf(width);
    const chroma_h = format.ceilHalf(height);
    copyPlane(s.u.data, s.u.stride, d.u.data, d.u.stride, chroma_w, chroma_h);
    copyPlane(s.v.data, s.v.stride, d.v.data, d.v.stride, chroma_w, chroma_h);
}

fn copyPlane(
    src: []const u8,
    src_stride: usize,
    dst: []u8,
    dst_stride: usize,
    width: usize,
    height: usize,
) void {
    var row: usize = 0;
    while (row < height) : (row += 1) {
        @memcpy(
            dst[row * dst_stride ..][0..width],
            src[row * src_stride ..][0..width],
        );
    }
}

fn cropPlane(
    src: []const u8,
    src_stride: usize,
    dst: []u8,
    dst_stride: usize,
    left: usize,
    top: usize,
    width: usize,
    height: usize,
) void {
    var row: usize = 0;
    while (row < height) : (row += 1) {
        const source_offset = (top + row) * src_stride + left;
        @memcpy(
            dst[row * dst_stride ..][0..width],
            src[source_offset..][0..width],
        );
    }
}

fn mirrorPlane(
    src: []const u8,
    src_stride: usize,
    dst: []u8,
    dst_stride: usize,
    width: usize,
    height: usize,
) void {
    var row: usize = 0;
    while (row < height) : (row += 1) {
        const src_row = src[row * src_stride ..][0..width];
        const dst_row = dst[row * dst_stride ..][0..width];
        var column: usize = 0;
        while (column < width) : (column += 1) {
            dst_row[column] = src_row[width - 1 - column];
        }
    }
}

/// Rotates one plane clockwise. Destination width is `height` and destination
/// height is `width` for 90 and 270 degrees.
fn rotatePlane(
    src: []const u8,
    src_stride: usize,
    dst: []u8,
    dst_stride: usize,
    src_width: usize,
    src_height: usize,
    rotation: format.Rotation,
) void {
    switch (rotation) {
        .none => copyPlane(src, src_stride, dst, dst_stride, src_width, src_height),
        .cw180 => {
            var row: usize = 0;
            while (row < src_height) : (row += 1) {
                var column: usize = 0;
                while (column < src_width) : (column += 1) {
                    dst[row * dst_stride + column] =
                        src[(src_height - 1 - row) * src_stride + (src_width - 1 - column)];
                }
            }
        },
        // Destination is src_height wide and src_width tall.
        .cw90 => {
            var row: usize = 0;
            while (row < src_width) : (row += 1) {
                var column: usize = 0;
                while (column < src_height) : (column += 1) {
                    dst[row * dst_stride + column] =
                        src[(src_height - 1 - column) * src_stride + row];
                }
            }
        },
        .cw270 => {
            var row: usize = 0;
            while (row < src_width) : (row += 1) {
                var column: usize = 0;
                while (column < src_height) : (column += 1) {
                    dst[row * dst_stride + column] =
                        src[column * src_stride + (src_width - 1 - row)];
                }
            }
        },
    }
}

fn scalePlanePoint(
    src: []const u8,
    src_stride: usize,
    dst: []u8,
    dst_stride: usize,
    src_width: u32,
    src_height: u32,
    dst_width: u32,
    dst_height: u32,
) void {
    const sw: usize = src_width;
    const sh: usize = src_height;
    const dw: usize = dst_width;
    const dh: usize = dst_height;

    var row: usize = 0;
    while (row < dh) : (row += 1) {
        const src_row = row * sh / dh;
        var column: usize = 0;
        while (column < dw) : (column += 1) {
            const src_column = column * sw / dw;
            dst[row * dst_stride + column] = src[src_row * src_stride + src_column];
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Fills luma with its index and chroma with 100+index / 200+index, so any
/// misplaced sample is visible in the assertion.
fn fillPattern(frame: *Frame) !void {
    const planes = try frame.planesMut();
    for (planes.y.data, 0..) |*byte, index| byte.* = @intCast(index);
    for (planes.u.data, 0..) |*byte, index| byte.* = @intCast(100 + index);
    for (planes.v.data, 0..) |*byte, index| byte.* = @intCast(200 + index);
}

fn expectLuma(frame: *const Frame, expected: []const u8) !void {
    const planes = try frame.planes();
    try std.testing.expectEqualSlices(u8, expected, planes.y.data[0..expected.len]);
}

test "copy is byte exact and carries metadata" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 4, 2, .i420);
    defer src.deinit();
    try fillPattern(&src);
    src.pts = std.Io.Timestamp.fromNanoseconds(42);

    var dst = try Frame.initBlank(gpa, 4, 2, .i420);
    defer dst.deinit();

    try copyFrame(&src, &dst);
    try std.testing.expectEqualSlices(u8, src.bytes(), dst.bytes());
    try std.testing.expectEqual(@as(i96, 42), dst.pts.nanoseconds);
}

test "rotate 90 swings the bottom left corner to the top" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 4, 2, .i420);
    defer src.deinit();
    try fillPattern(&src); // luma 0..7 across a 4x2 grid

    var dst = try Frame.initBlank(gpa, 2, 4, .i420);
    defer dst.deinit();

    try rotate(&src, &dst, .cw90);
    try expectLuma(&dst, &.{
        4, 0,
        5, 1,
        6, 2,
        7, 3,
    });
}

test "rotate 180 and 270" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 4, 2, .i420);
    defer src.deinit();
    try fillPattern(&src);

    var reversed = try Frame.initBlank(gpa, 4, 2, .i420);
    defer reversed.deinit();
    try rotate(&src, &reversed, .cw180);
    try expectLuma(&reversed, &.{
        7, 6, 5, 4,
        3, 2, 1, 0,
    });

    var turned = try Frame.initBlank(gpa, 2, 4, .i420);
    defer turned.deinit();
    try rotate(&src, &turned, .cw270);
    try expectLuma(&turned, &.{
        3, 7,
        2, 6,
        1, 5,
        0, 4,
    });
}

test "rotate moves chroma with the luma" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 4, 2, .i420);
    defer src.deinit();
    try fillPattern(&src); // chroma is 2x1: u = [100, 101]

    var dst = try Frame.initBlank(gpa, 2, 4, .i420);
    defer dst.deinit();
    try rotate(&src, &dst, .cw90);

    const planes = try dst.planes();
    // Destination chroma is 1x2 and keeps the two samples in order.
    try std.testing.expectEqualSlices(u8, &.{ 100, 101 }, planes.u.data[0..2]);
}

test "mirror flips each row" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 4, 2, .i420);
    defer src.deinit();
    try fillPattern(&src);

    var dst = try Frame.initBlank(gpa, 4, 2, .i420);
    defer dst.deinit();
    try mirrorHorizontal(&src, &dst);

    try expectLuma(&dst, &.{
        3, 2, 1, 0,
        7, 6, 5, 4,
    });

    const planes = try dst.planes();
    try std.testing.expectEqualSlices(u8, &.{ 101, 100 }, planes.u.data[0..2]);
}

test "crop takes a sub-rectangle of both luma and chroma" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 4, 4, .i420);
    defer src.deinit();
    try fillPattern(&src); // luma 0..15, chroma 2x2 = 100..103 / 200..203

    var dst = try Frame.initBlank(gpa, 2, 2, .i420);
    defer dst.deinit();
    try crop(&src, &dst, .{ .left = 2, .top = 2, .right = 4, .bottom = 4 });

    try expectLuma(&dst, &.{ 10, 11, 14, 15 });

    const planes = try dst.planes();
    try std.testing.expectEqualSlices(u8, &.{103}, planes.u.data[0..1]);
    try std.testing.expectEqualSlices(u8, &.{203}, planes.v.data[0..1]);
}

test "crop rejects odd origins, odd sizes and out of bounds rectangles" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 4, 4, .i420);
    defer src.deinit();
    try fillPattern(&src);

    var dst = try Frame.initBlank(gpa, 2, 2, .i420);
    defer dst.deinit();

    try std.testing.expectError(error.InvalidRect, crop(&src, &dst, .{ .left = 1, .top = 0, .right = 3, .bottom = 2 }));
    try std.testing.expectError(error.InvalidRect, crop(&src, &dst, .{ .left = 0, .top = 0, .right = 3, .bottom = 2 }));
    try std.testing.expectError(error.InvalidRect, crop(&src, &dst, .{ .left = 2, .top = 2, .right = 2, .bottom = 4 }));
    try std.testing.expectError(error.RectOutOfBounds, crop(&src, &dst, .{ .left = 0, .top = 0, .right = 6, .bottom = 2 }));
    try std.testing.expectError(error.RectOutOfBounds, crop(&src, &dst, .{ .left = -2, .top = 0, .right = 2, .bottom = 2 }));
}

test "point scaling duplicates pixels in each plane" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 2, 2, .i420);
    defer src.deinit();
    try fillPattern(&src); // luma 0,1,2,3 ; chroma 1x1

    var dst = try Frame.initBlank(gpa, 4, 4, .i420);
    defer dst.deinit();
    try scalePoint(&src, &dst);

    try expectLuma(&dst, &.{
        0, 0, 1, 1,
        0, 0, 1, 1,
        2, 2, 3, 3,
        2, 2, 3, 3,
    });

    const planes = try dst.planes();
    // 2x2 chroma, all four samples from the single source sample.
    try std.testing.expectEqualSlices(u8, &.{ 100, 100, 100, 100 }, planes.u.data[0..4]);
}

test "operations reject mismatched frames" {
    const gpa = std.testing.allocator;

    var src = try Frame.initBlank(gpa, 4, 2, .i420);
    defer src.deinit();
    try fillPattern(&src);

    var wrong_size = try Frame.initBlank(gpa, 2, 2, .i420);
    defer wrong_size.deinit();
    try std.testing.expectError(error.SizeMismatch, copyFrame(&src, &wrong_size));
    try std.testing.expectError(error.SizeMismatch, rotate(&src, &wrong_size, .cw90));

    var rgb = try Frame.initBlank(gpa, 4, 2, .rgb24);
    defer rgb.deinit();
    try std.testing.expectError(error.NotI420, copyFrame(&src, &rgb));
    try std.testing.expectError(error.NotI420, copyFrame(&rgb, &src));

    try std.testing.expectError(error.Aliasing, copyFrame(&src, &src));
}
