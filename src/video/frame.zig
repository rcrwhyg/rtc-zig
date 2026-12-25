//! Owned video frame buffers with plane views.
//!
//! Reference: `davidapp/rtcbook/Common/Video/DVideoFrame.h/.cpp`.
//!
//! The upstream container is atomic-reference-counted so a frame can be handed
//! to several threads without copying. This port is **single-owner** instead:
//! a `Frame` owns its storage, moves by value, and is copied explicitly with
//! `copy()`. That keeps ownership visible and avoids an allocator call per
//! share. When the render queue needs shared frames, it can move them into the
//! queue rather than clone them.
//!
//! Also dropped deliberately: `DMemType::CVPixelBuffer`, the SEI blob and the
//! `void*` user pointer. Those are escape hatches for platform code; the
//! platform backends in `src/video/platform/` will carry their own handles.
//!
//! Timestamps are `std.Io.Timestamp` (nanoseconds), matching `common/time.zig`.
//! Upstream keeps `cts`, `dts` and `pts` separately; only the presentation
//! timestamp matters before the codec lessons, so that is what this struct stores.

const std = @import("std");
const format = @import("format.zig");

/// One plane of a frame. `stride` may exceed the visible width.
pub const Plane = struct {
    data: []u8,
    stride: usize,
};

pub const Planes = struct {
    y: Plane,
    u: Plane,
    v: Plane,
};

/// Read-only plane view, for operations that only consume a frame.
pub const ConstPlane = struct {
    data: []const u8,
    stride: usize,
};

pub const ConstPlanes = struct {
    y: ConstPlane,
    u: ConstPlane,
    v: ConstPlane,
};

pub const InitError = error{
    /// `unknown` or `mjpg`: no byte count can be derived from the dimensions.
    UnsupportedFormat,
    /// Width or height is zero.
    EmptyFrame,
    /// The supplied buffer does not match the frame size exactly.
    SizeMismatch,
};

pub const PlaneError = error{
    /// The format is packed, not planar.
    NotPlanar,
    /// Chroma is interleaved (`nv12` / `nv21`), so there are no separate U and
    /// V planes to expose.
    InterleavedChroma,
};

pub const Frame = struct {
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    /// Row stride of the luma plane (or of the packed data).
    line_size: usize,
    pixel_format: format.PixelFormat,
    /// Clockwise rotation needed to display the frame upright.
    rotation: format.Rotation = .none,
    /// Presentation timestamp.
    pts: std.Io.Timestamp = std.Io.Timestamp.zero,
    storage: []u8,

    /// Allocates a zeroed frame.
    pub fn initBlank(
        gpa: std.mem.Allocator,
        width: u32,
        height: u32,
        pixel_format: format.PixelFormat,
    ) (InitError || std.mem.Allocator.Error)!Frame {
        const size = try checkedSize(width, height, pixel_format);
        const storage = try gpa.alloc(u8, size);
        @memset(storage, 0);

        return .{
            .gpa = gpa,
            .width = width,
            .height = height,
            .line_size = format.lineSize(pixel_format, width).?,
            .pixel_format = pixel_format,
            .storage = storage,
        };
    }

    /// Allocates a frame and copies `source` into it. `source` must be exactly
    /// one frame long; partial copies would silently produce garbage planes.
    pub fn initCopy(
        gpa: std.mem.Allocator,
        source: []const u8,
        width: u32,
        height: u32,
        pixel_format: format.PixelFormat,
    ) (InitError || std.mem.Allocator.Error)!Frame {
        const size = try checkedSize(width, height, pixel_format);
        if (source.len != size) return error.SizeMismatch;

        const storage = try gpa.alloc(u8, size);
        @memcpy(storage, source);

        return .{
            .gpa = gpa,
            .width = width,
            .height = height,
            .line_size = format.lineSize(pixel_format, width).?,
            .pixel_format = pixel_format,
            .storage = storage,
        };
    }

    pub fn deinit(self: *Frame) void {
        self.gpa.free(self.storage);
        self.* = undefined;
    }

    pub fn byteSize(self: *const Frame) usize {
        return self.storage.len;
    }

    pub fn bytes(self: *const Frame) []const u8 {
        return self.storage;
    }

    pub fn bytesMut(self: *Frame) []u8 {
        return self.storage;
    }

    pub fn zero(self: *Frame) void {
        @memset(self.storage, 0);
    }

    pub fn imageFormat(self: *const Frame) format.ImageFormat {
        return .{ .width = self.width, .height = self.height, .format = self.pixel_format };
    }

    /// Chroma stride for 4:2:0 formats.
    pub fn chromaLineSize(self: *const Frame) ?usize {
        return format.chromaLineSize(self.pixel_format, self.width);
    }

    /// Plane views into the frame storage.
    ///
    /// `i420` is Y, U, V. `yv12` stores V before U, so the returned `u` and `v`
    /// point into the storage in that order but keep their semantic names.
    pub fn planes(self: *const Frame) PlaneError!ConstPlanes {
        const l = try self.layout();
        return .{
            .y = .{ .data = self.storage[l.y.start..][0..l.y.len], .stride = self.line_size },
            .u = .{ .data = self.storage[l.u.start..][0..l.u.len], .stride = l.uv_stride },
            .v = .{ .data = self.storage[l.v.start..][0..l.v.len], .stride = l.uv_stride },
        };
    }

    /// Mutable plane views, for filters and format conversion.
    pub fn planesMut(self: *Frame) PlaneError!Planes {
        const l = try self.layout();
        const storage = self.storage;
        return .{
            .y = .{ .data = storage[l.y.start..][0..l.y.len], .stride = self.line_size },
            .u = .{ .data = storage[l.u.start..][0..l.u.len], .stride = l.uv_stride },
            .v = .{ .data = storage[l.v.start..][0..l.v.len], .stride = l.uv_stride },
        };
    }

    const Range = struct { start: usize, len: usize };
    const Layout = struct { y: Range, u: Range, v: Range, uv_stride: usize };

    fn layout(self: *const Frame) PlaneError!Layout {
        const y_size = @as(usize, self.width) * self.height;
        const chroma_w = @as(usize, format.ceilHalf(self.width));
        const chroma_h = @as(usize, format.ceilHalf(self.height));
        const chroma_size = chroma_w * chroma_h;

        return switch (self.pixel_format) {
            .i420 => .{
                .y = .{ .start = 0, .len = y_size },
                .u = .{ .start = y_size, .len = chroma_size },
                .v = .{ .start = y_size + chroma_size, .len = chroma_size },
                .uv_stride = chroma_w,
            },
            // YV12 stores V first, then U.
            .yv12 => .{
                .y = .{ .start = 0, .len = y_size },
                .u = .{ .start = y_size + chroma_size, .len = chroma_size },
                .v = .{ .start = y_size, .len = chroma_size },
                .uv_stride = chroma_w,
            },
            .nv12, .nv21 => return error.InterleavedChroma,
            else => return error.NotPlanar,
        };
    }

    /// Deep copy, including timestamp and rotation.
    pub fn copy(self: *const Frame) (InitError || std.mem.Allocator.Error)!Frame {
        var result = try initCopy(
            self.gpa,
            self.storage,
            self.width,
            self.height,
            self.pixel_format,
        );
        result.rotation = self.rotation;
        result.pts = self.pts;
        return result;
    }
};

fn checkedSize(width: u32, height: u32, pixel_format: format.PixelFormat) InitError!usize {
    if (width == 0 or height == 0) return error.EmptyFrame;
    return format.frameSize(pixel_format, width, height) orelse error.UnsupportedFormat;
}

test "blank i420 frame has the expected plane geometry" {
    const gpa = std.testing.allocator;
    var frame = try Frame.initBlank(gpa, 3, 3, .i420);
    defer frame.deinit();

    // 9 luma + 2*2 U + 2*2 V.
    try std.testing.expectEqual(@as(usize, 17), frame.byteSize());
    try std.testing.expectEqual(@as(usize, 3), frame.line_size);
    try std.testing.expectEqual(@as(?usize, 2), frame.chromaLineSize());

    for (frame.bytes()) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    const planes = try frame.planesMut();
    try std.testing.expectEqual(@as(usize, 9), planes.y.data.len);
    try std.testing.expectEqual(@as(usize, 4), planes.u.data.len);
    try std.testing.expectEqual(@as(usize, 4), planes.v.data.len);
    try std.testing.expectEqual(@as(usize, 3), planes.y.stride);
    try std.testing.expectEqual(@as(usize, 2), planes.u.stride);
    try std.testing.expectEqual(@as(usize, 2), planes.v.stride);
}

test "plane views address the right regions" {
    const gpa = std.testing.allocator;

    var planar = try Frame.initBlank(gpa, 2, 2, .i420);
    defer planar.deinit();
    {
        const planes = try planar.planesMut();
        @memset(planes.y.data, 0x11);
        @memset(planes.u.data, 0x22);
        @memset(planes.v.data, 0x33);
    }
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x11, 0x11, 0x11, 0x22, 0x33 }, planar.bytes());

    var swapped = try Frame.initBlank(gpa, 2, 2, .yv12);
    defer swapped.deinit();
    {
        const planes = try swapped.planesMut();
        @memset(planes.y.data, 0x11);
        @memset(planes.u.data, 0x22);
        @memset(planes.v.data, 0x33);
    }
    // YV12 stores V first, then U.
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x11, 0x11, 0x11, 0x33, 0x22 }, swapped.bytes());
}

test "packed and interleaved formats reject plane access" {
    const gpa = std.testing.allocator;

    var rgb = try Frame.initBlank(gpa, 2, 2, .rgb24);
    defer rgb.deinit();
    try std.testing.expectError(error.NotPlanar, rgb.planes());

    var nv12 = try Frame.initBlank(gpa, 2, 2, .nv12);
    defer nv12.deinit();
    try std.testing.expectError(error.InterleavedChroma, nv12.planes());
}

test "initCopy validates the buffer size" {
    const gpa = std.testing.allocator;

    const source: [12]u8 = @splat(1); // 2x2 rgb24
    var frame = try Frame.initCopy(gpa, &source, 2, 2, .rgb24);
    defer frame.deinit();
    try std.testing.expectEqualSlices(u8, &source, frame.bytes());

    try std.testing.expectError(error.SizeMismatch, Frame.initCopy(gpa, source[0..11], 2, 2, .rgb24));
    try std.testing.expectError(error.SizeMismatch, Frame.initCopy(gpa, &source, 2, 2, .argb));
}

test "unsupported and empty frames are rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedFormat, Frame.initBlank(gpa, 2, 2, .mjpg));
    try std.testing.expectError(error.UnsupportedFormat, Frame.initBlank(gpa, 2, 2, .unknown));
    try std.testing.expectError(error.EmptyFrame, Frame.initBlank(gpa, 0, 2, .i420));
    try std.testing.expectError(error.EmptyFrame, Frame.initBlank(gpa, 2, 0, .i420));
}

test "copy is independent and keeps metadata" {
    const gpa = std.testing.allocator;

    var original = try Frame.initBlank(gpa, 2, 2, .i420);
    defer original.deinit();
    original.pts = std.Io.Timestamp.fromNanoseconds(123_456_789);
    original.rotation = .cw90;
    original.bytesMut()[0] = 0xAB;

    var clone = try original.copy();
    defer clone.deinit();

    try std.testing.expectEqual(@as(usize, 6), clone.byteSize());
    try std.testing.expectEqual(@as(u8, 0xAB), clone.bytes()[0]);
    try std.testing.expectEqual(original.pts.nanoseconds, clone.pts.nanoseconds);
    try std.testing.expectEqual(format.Rotation.cw90, clone.rotation);

    clone.bytesMut()[0] = 0xCD;
    try std.testing.expectEqual(@as(u8, 0xAB), original.bytes()[0]);
    try std.testing.expectEqual(@as(u8, 0xCD), clone.bytes()[0]);
}

test "zero clears the buffer" {
    const gpa = std.testing.allocator;
    var frame = try Frame.initBlank(gpa, 4, 4, .rgb24);
    defer frame.deinit();

    @memset(frame.bytesMut(), 0xFF);
    frame.zero();
    for (frame.bytes()) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "imageFormat reports the frame shape" {
    const gpa = std.testing.allocator;
    var frame = try Frame.initBlank(gpa, 640, 480, .nv12);
    defer frame.deinit();

    const info = frame.imageFormat();
    try std.testing.expectEqual(@as(u32, 640), info.width);
    try std.testing.expectEqual(@as(u32, 480), info.height);
    try std.testing.expectEqual(format.PixelFormat.nv12, info.format);
    try std.testing.expectEqual(@as(?usize, 640 * 480 + 320 * 240 * 2), info.byteSize());
}
