//! Pixel formats, geometry and the arithmetic that goes with them.
//!
//! Reference: `davidapp/rtcbook/Common/Video/DVideoDefines.h` and
//! `DVideoFrame::DefaultLineSize` / `AllocFrame` in
//! `davidapp/rtcbook/Common/Video/DVideoFrame.cpp`.
//!
//! Two upstream gaps are filled here rather than copied:
//!
//!   * `DefaultLineSize` returns `0` for `YV12`, `NV12`, `NV21` and `MJPG`.
//!     A zero stride is indistinguishable from "not supported", so this module
//!     returns `null` and covers the 4:2:0 formats.
//!   * The C++ comments for the four 32-bit channel orders contradict their
//!     own names. Only the size matters here, so the names are kept verbatim
//!     and the ambiguity is documented instead of guessed at.

const std = @import("std");

/// Pixel layout of a frame buffer.
pub const PixelFormat = enum(u8) {
    unknown = 0,
    /// 3 bytes per pixel.
    rgb24,
    /// Like `rgb24` but stored bottom-up with rows padded to 4 bytes, matching
    /// a BMP pixel array.
    raw,
    /// 4 bytes per pixel. The channel order is whatever the name says in
    /// memory; the upstream comments for these four are inconsistent.
    argb,
    abgr,
    bgra,
    rgba,
    /// 16 bits per pixel.
    rgb565,
    /// Planar 4:2:0: full Y plane, then half-size U, then half-size V.
    i420,
    /// Planar 4:2:0, chroma planes in V, U order.
    yv12,
    /// Y plane, then interleaved U/V samples.
    nv12,
    /// Y plane, then interleaved V/U samples.
    nv21,
    /// Packed 4:2:2: Y0 U0 Y1 V0.
    yuy2,
    /// Compressed; a frame has no fixed size.
    mjpg,

    /// Whether rows are stored as separate luma and chroma planes.
    pub fn isPlanar(self: PixelFormat) bool {
        return switch (self) {
            .i420, .yv12, .nv12, .nv21 => true,
            else => false,
        };
    }

    /// Whether the format stores chroma at half resolution in both dimensions.
    pub fn is420(self: PixelFormat) bool {
        return self.isPlanar();
    }

    /// Whether the byte count is derived from the dimensions.
    pub fn hasFixedSize(self: PixelFormat) bool {
        return self != .unknown and self != .mjpg;
    }
};

/// Rounds a dimension down to whole chroma samples, rounding up.
/// Mirrors `GetI420UV_Width` / `GetI420UV_Height`: 3 -> 2, 4 -> 2.
pub fn ceilHalf(value: u32) u32 {
    return value / 2 + value % 2;
}

fn roundUp4(value: usize) usize {
    return (value + 3) & ~@as(usize, 3);
}

/// Bytes per row of the luma plane, or `null` when the format has no fixed
/// layout. Mirrors `DVideoFrame::DefaultLineSize`, extended to the 4:2:0
/// formats that upstream leaves at `0`.
pub fn lineSize(pixel: PixelFormat, width: u32) ?usize {
    const w: usize = width;
    return switch (pixel) {
        .i420, .yv12, .nv12, .nv21 => w,
        .rgb565, .yuy2 => w * 2,
        .rgb24 => w * 3,
        .argb, .abgr, .bgra, .rgba => w * 4,
        .raw => roundUp4(w * 3),
        .unknown, .mjpg => null,
    };
}

/// Chroma plane stride for a 4:2:0 format; null for anything else.
pub fn chromaLineSize(pixel: PixelFormat, width: u32) ?usize {
    if (!pixel.is420()) return null;
    return ceilHalf(width);
}

/// Total bytes a frame of this shape occupies, or `null` when the format has
/// no fixed size. Zero dimensions yield zero.
pub fn frameSize(pixel: PixelFormat, width: u32, height: u32) ?usize {
    const stride = lineSize(pixel, width) orelse return null;
    if (width == 0 or height == 0) return 0;

    if (pixel.is420()) {
        const luma = @as(usize, width) * height;
        const chroma = @as(usize, ceilHalf(width)) * ceilHalf(height);
        // Two chroma planes' worth of samples, whether planar or interleaved.
        return luma + chroma * 2;
    }
    return stride * height;
}

/// Milliseconds of a frame at `fps`, as an integer. Used for pacing.
pub fn frameIntervalMilliseconds(fps: u32) ?u32 {
    if (fps == 0) return null;
    return 1000 / fps;
}

pub const Rect = struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,

    pub fn width(self: Rect) i32 {
        return self.right - self.left;
    }

    pub fn height(self: Rect) i32 {
        return self.bottom - self.top;
    }

    pub fn isEmpty(self: Rect) bool {
        return self.width() <= 0 or self.height() <= 0;
    }
};

/// Clockwise rotation needed to display the frame upright.
pub const Rotation = enum(u16) {
    none = 0,
    cw90 = 90,
    cw180 = 180,
    cw270 = 270,

    /// Whether displaying the frame swaps width and height.
    pub fn swapsDimensions(self: Rotation) bool {
        return self == .cw90 or self == .cw270;
    }
};

/// How to fit a source rectangle into a destination rectangle.
pub const ScaleMode = enum(u8) {
    /// Fill the destination, cropping the overflow. Keeps aspect ratio.
    crop = 0,
    /// Fit inside the destination, letterboxing. Keeps aspect ratio.
    fill = 1,
    /// Stretch to the destination, distorting if needed.
    stretch = 2,
};

/// YUV matrix and range used when converting to or from RGB.
pub const ColorSpace = enum(u8) {
    bt601_limited = 0,
    bt601_full = 1,
    bt709_limited = 2,
    bt709_full = 3,
};

/// Width, height and pixel format; the part of a frame header that is compared
/// when renegotiating a capture format.
pub const ImageFormat = struct {
    width: u32 = 0,
    height: u32 = 0,
    format: PixelFormat = .unknown,

    pub fn eql(a: ImageFormat, b: ImageFormat) bool {
        return a.width == b.width and a.height == b.height and a.format == b.format;
    }

    /// Bytes for one frame, or null for compressed formats.
    pub fn byteSize(self: ImageFormat) ?usize {
        return frameSize(self.format, self.width, self.height);
    }
};

test "line sizes match the upstream table" {
    // DVideoFrame::DefaultLineSize
    try std.testing.expectEqual(@as(?usize, 640), lineSize(.i420, 640));
    try std.testing.expectEqual(@as(?usize, 1280), lineSize(.rgb565, 640));
    try std.testing.expectEqual(@as(?usize, 1280), lineSize(.yuy2, 640));
    try std.testing.expectEqual(@as(?usize, 1920), lineSize(.rgb24, 640));
    try std.testing.expectEqual(@as(?usize, 2560), lineSize(.bgra, 640));
    try std.testing.expectEqual(@as(?usize, 2560), lineSize(.rgba, 640));

    try std.testing.expectEqual(@as(?usize, null), lineSize(.unknown, 640));
    try std.testing.expectEqual(@as(?usize, null), lineSize(.mjpg, 640));
}

test "raw rows are padded to a four byte boundary" {
    // 3 pixels -> 9 bytes -> 12; already aligned widths are unchanged.
    try std.testing.expectEqual(@as(?usize, 12), lineSize(.raw, 3));
    try std.testing.expectEqual(@as(?usize, 12), lineSize(.raw, 4));
    try std.testing.expectEqual(@as(?usize, 16), lineSize(.raw, 5));
    try std.testing.expectEqual(@as(?usize, 1920), lineSize(.raw, 640));
}

test "chroma dimensions round odd sizes up" {
    try std.testing.expectEqual(@as(u32, 2), ceilHalf(3));
    try std.testing.expectEqual(@as(u32, 2), ceilHalf(4));
    try std.testing.expectEqual(@as(u32, 1), ceilHalf(1));
    try std.testing.expectEqual(@as(u32, 0), ceilHalf(0));
    try std.testing.expectEqual(@as(u32, 5), ceilHalf(10));
}

test "frame sizes for the 4:2:0 formats agree" {
    // 640x480 I420: 307200 + 320*240*2.
    const expected: usize = 640 * 480 + 320 * 240 * 2;
    try std.testing.expectEqual(@as(?usize, expected), frameSize(.i420, 640, 480));
    try std.testing.expectEqual(@as(?usize, expected), frameSize(.yv12, 640, 480));
    try std.testing.expectEqual(@as(?usize, expected), frameSize(.nv12, 640, 480));
    try std.testing.expectEqual(@as(?usize, expected), frameSize(.nv21, 640, 480));

    // Odd dimensions: 3x3 -> Y 9 + ceil(3/2)^2 * 2 = 9 + 4 + 4.
    try std.testing.expectEqual(@as(?usize, 17), frameSize(.i420, 3, 3));
    // 1x1 still has one chroma sample per plane.
    try std.testing.expectEqual(@as(?usize, 3), frameSize(.i420, 1, 1));
}

test "packed frame sizes are stride times height" {
    try std.testing.expectEqual(@as(?usize, 640 * 480 * 3), frameSize(.rgb24, 640, 480));
    try std.testing.expectEqual(@as(?usize, 640 * 480 * 4), frameSize(.argb, 640, 480));
    try std.testing.expectEqual(@as(?usize, 640 * 480 * 2), frameSize(.rgb565, 640, 480));
    // 3x3 RAW: 12-byte rows, 3 rows.
    try std.testing.expectEqual(@as(?usize, 36), frameSize(.raw, 3, 3));
}

test "raw layout matches the 24bit.bmp sample" {
    // davidapp/rtcbook/Data/Image/24bit.bmp is 518x292, 24 bits per pixel. Its pixel
    // array is 454352 bytes; with the 54-byte header the file is 454406 bytes.
    try std.testing.expectEqual(@as(?usize, 1556), lineSize(.raw, 518));
    try std.testing.expectEqual(@as(?usize, 454_352), frameSize(.raw, 518, 292));
}

test "frame size edge cases" {
    try std.testing.expectEqual(@as(?usize, null), frameSize(.mjpg, 640, 480));
    try std.testing.expectEqual(@as(?usize, null), frameSize(.unknown, 640, 480));
    try std.testing.expectEqual(@as(?usize, 0), frameSize(.i420, 0, 480));
    try std.testing.expectEqual(@as(?usize, 0), frameSize(.rgb24, 640, 0));
}

test "rect and rotation helpers" {
    const rect: Rect = .{ .left = 10, .top = 20, .right = 110, .bottom = 80 };
    try std.testing.expectEqual(@as(i32, 100), rect.width());
    try std.testing.expectEqual(@as(i32, 60), rect.height());
    try std.testing.expect(!rect.isEmpty());
    try std.testing.expect((Rect{}).isEmpty());

    try std.testing.expect(Rotation.cw90.swapsDimensions());
    try std.testing.expect(Rotation.cw270.swapsDimensions());
    try std.testing.expect(!Rotation.cw180.swapsDimensions());
    try std.testing.expect(!Rotation.none.swapsDimensions());
}

test "image format comparison ignores nothing" {
    const a: ImageFormat = .{ .width = 640, .height = 480, .format = .i420 };
    const b: ImageFormat = .{ .width = 640, .height = 480, .format = .i420 };
    const c: ImageFormat = .{ .width = 1280, .height = 480, .format = .i420 };

    try std.testing.expect(a.eql(b));
    try std.testing.expect(!a.eql(c));
    try std.testing.expectEqual(@as(?usize, 640 * 480 + 320 * 240 * 2), a.byteSize());
}

test "fps to interval" {
    try std.testing.expectEqual(@as(?u32, 16), frameIntervalMilliseconds(60));
    try std.testing.expectEqual(@as(?u32, 33), frameIntervalMilliseconds(30));
    try std.testing.expectEqual(@as(?u32, 40), frameIntervalMilliseconds(25));
    try std.testing.expectEqual(@as(?u32, null), frameIntervalMilliseconds(0));
}
