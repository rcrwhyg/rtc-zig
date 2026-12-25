//! Shared types for video capture.
//!
//! Kept separate from `capture.zig` so platform backends can import the types
//! without creating an import cycle.

const std = @import("std");
const format = @import("format.zig");
const Frame = @import("frame.zig").Frame;

/// A capture device. Both strings are owned by the caller; release them with
/// `freeDevices`.
pub const DeviceInfo = struct {
    /// Stable identifier used to open the device. On Windows this is the
    /// DirectShow symbolic link (`\\?\usb#vid_...`), not a display name.
    id: []u8,
    /// Human-readable name, usually the same string the system settings show.
    name: []u8,

    pub fn deinit(self: *DeviceInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        self.* = undefined;
    }
};

/// Frees a device list returned by `capture.enumerate`.
pub fn freeDevices(gpa: std.mem.Allocator, devices: []DeviceInfo) void {
    for (devices) |*device| device.deinit(gpa);
    gpa.free(devices);
}

/// Requested capture parameters. Zero dimensions or frame rate mean "let the
/// device choose", which then shows up in `Info`.
pub const Config = struct {
    width: u32 = 640,
    height: u32 = 480,
    fps: u32 = 30,
    /// The backend converts to this before handing a frame to the callback.
    /// Only `i420` is accepted today; dealing with one output layout keeps the
    /// capture path and the render path independent of the driver's format.
    output_format: format.PixelFormat = .i420,
};

/// What the device actually agreed to.
pub const Info = struct {
    width: u32,
    height: u32,
    fps: u32,
    /// The driver-side format the backend converted from.
    source_format: format.PixelFormat,
};

/// Called on the capture thread for every frame. The handler owns the frame
/// and must call `frame.deinit()`. Frames are single-owner by design; see
/// `video/frame.zig`.
pub const FrameHandler = *const fn (frame: Frame, user: ?*anyopaque) void;
