//! OpenH264 backend: flat C bridge (`openh264_shim.c`) over the pinned DLL.
//!
//! The bridge is compiled as C and loads `openh264-4.dll` with
//! `LoadLibraryExA` from a canonical absolute path, so calling the codec never
//! depends on the MinGW/MSVC C++ class ABI or Windows DLL search-path rules.

const std = @import("std");
const Frame = @import("../video/frame.zig").Frame;
const binary = @import("openh264_binary.zig");

extern fn rtc_h264_load(path: ?[*:0]const u8) c_int;
extern fn rtc_h264_last_error() [*:0]const u8;
extern fn rtc_h264_create() ?*anyopaque;
extern fn rtc_h264_destroy(handle: ?*anyopaque) void;
extern fn rtc_h264_decode(
    handle: ?*anyopaque,
    data: [*]const u8,
    size: c_int,
    y: [*]u8,
    u: [*]u8,
    v: [*]u8,
    stride_y: c_int,
    stride_u: c_int,
    stride_v: c_int,
    max_w: c_int,
    max_h: c_int,
    out_w: *c_int,
    out_h: *c_int,
) c_int;
extern fn rtc_h264_flush(
    handle: ?*anyopaque,
    y: [*]u8,
    u: [*]u8,
    v: [*]u8,
    stride_y: c_int,
    stride_u: c_int,
    stride_v: c_int,
    max_w: c_int,
    max_h: c_int,
    out_w: *c_int,
    out_h: *c_int,
) c_int;

pub const Decoder = struct {
    handle: *anyopaque,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, dll_path: []const u8) !Decoder {
        if (dll_path.len == 0) return error.OpenH264Unavailable;

        const canonical = std.Io.Dir.cwd().realPathFileAlloc(io, dll_path, gpa) catch
            return error.OpenH264Unavailable;
        defer gpa.free(canonical);

        const bytes = std.Io.Dir.cwd().readFileAlloc(
            io,
            canonical,
            gpa,
            .limited(binary.max_binary_bytes),
        ) catch return error.OpenH264Unavailable;
        defer gpa.free(bytes);

        if (!binary.isTrustedDll(bytes)) return error.OpenH264HashMismatch;
        if (rtc_h264_load(canonical.ptr) != 0) {
            return error.OpenH264Unavailable;
        }
        const handle = rtc_h264_create() orelse return error.CreateFailed;
        return .{ .handle = handle };
    }

    pub fn deinit(self: *Decoder) void {
        rtc_h264_destroy(self.handle);
        self.* = undefined;
    }

    /// Feeds one Annex-B access unit. Returns null when the decoder has no
    /// picture yet (SPS/PPS only), and owns the returned I420 frame.
    pub fn decode(
        self: *Decoder,
        gpa: std.mem.Allocator,
        access_unit: []const u8,
        width: u32,
        height: u32,
    ) !?Frame {
        if (access_unit.len == 0 or access_unit.len > std.math.maxInt(c_int)) {
            return error.InvalidAccessUnit;
        }
        var frame = try Frame.initBlank(gpa, width, height, .i420);
        errdefer frame.deinit();
        const planes = try frame.planesMut();

        var out_w: c_int = 0;
        var out_h: c_int = 0;
        const result = rtc_h264_decode(
            self.handle,
            access_unit.ptr,
            @intCast(access_unit.len),
            planes.y.data.ptr,
            planes.u.data.ptr,
            planes.v.data.ptr,
            @intCast(planes.y.stride),
            @intCast(planes.u.stride),
            @intCast(planes.v.stride),
            @intCast(width),
            @intCast(height),
            &out_w,
            &out_h,
        );
        return finish(frame, result, out_w, out_h, width, height);
    }

    /// Drains delayed pictures after the last access unit.
    pub fn flush(
        self: *Decoder,
        gpa: std.mem.Allocator,
        width: u32,
        height: u32,
    ) !?Frame {
        var frame = try Frame.initBlank(gpa, width, height, .i420);
        errdefer frame.deinit();
        const planes = try frame.planesMut();

        var out_w: c_int = 0;
        var out_h: c_int = 0;
        const result = rtc_h264_flush(
            self.handle,
            planes.y.data.ptr,
            planes.u.data.ptr,
            planes.v.data.ptr,
            @intCast(planes.y.stride),
            @intCast(planes.u.stride),
            @intCast(planes.v.stride),
            @intCast(width),
            @intCast(height),
            &out_w,
            &out_h,
        );
        return finish(frame, result, out_w, out_h, width, height);
    }

    /// Human-readable reason for the last failed call.
    pub fn lastError() []const u8 {
        return std.mem.span(rtc_h264_last_error());
    }

    fn finish(
        frame: Frame,
        result: c_int,
        out_w: c_int,
        out_h: c_int,
        width: u32,
        height: u32,
    ) !?Frame {
        switch (result) {
            1 => {},
            0 => {
                // No picture yet, but the call succeeded. Free the scratch
                // frame here; the caller's `errdefer` only runs on errors.
                var unused = frame;
                unused.deinit();
                return null;
            },
            // Let the caller's `errdefer` free the frame exactly once.
            -2 => return error.SizeMismatch,
            else => return error.DecodeFailed,
        }
        if (out_w != width or out_h != height) return error.SizeMismatch;
        return frame;
    }
};
