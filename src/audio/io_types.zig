//! Shared types for audio devices, capture and render.
//!
//! Kept in one file so the platform backends and the public wrappers can import
//! them without cycles.

const std = @import("std");
const format = @import("format.zig");

pub const Flow = enum(c_int) {
    capture = 0,
    render = 1,
};

pub const DeviceInfo = struct {
    id: []u8,
    name: []u8,

    pub fn deinit(self: *DeviceInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        self.* = undefined;
    }
};

pub fn freeDevices(gpa: std.mem.Allocator, devices: []DeviceInfo) void {
    for (devices) |*device| device.deinit(gpa);
    gpa.free(devices);
}

/// What the device actually uses. WASAPI shared mode reports float32 at the
/// system mix rate; the wrapper never resamples behind the caller's back.
pub const Info = struct {
    format: format.AudioFormat,
    /// Typical engine period in frames (capture packet size).
    block_frames: u32,
    /// Buffer capacity in frames. Render fills this much per callback.
    buffer_frames: u32,
};

pub const CaptureConfig = struct {
    /// Requested buffer duration. The engine may round it up.
    block_ms: u32 = 10,
};

pub const RenderConfig = struct {
    block_ms: u32 = 10,
};

/// Capture callback. `samples` is interleaved float32 and only valid for the
/// duration of the call; copy what you need.
pub const CaptureHandler = *const fn (
    samples: []const f32,
    info: Info,
    qpc_100ns: u64,
    user: ?*anyopaque,
) void;

/// Render callback. Fill every sample; the buffer is interleaved float32.
pub const RenderHandler = *const fn (
    samples: []f32,
    info: Info,
    user: ?*anyopaque,
) void;
