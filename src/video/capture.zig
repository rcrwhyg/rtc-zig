//! Video capture interface.
//!
//! Reference: `davidapp/rtcbook/Common/COMBridge/WinDSVideoCapture.*` (DirectShow)
//! and the upstream `ch02` examples that receive frames through a callback.
//!
//! The interface hides the platform:
//!
//!   * enumerate devices and return owned names/ids;
//!   * open one device with a requested size/fps;
//!   * receive I420 frames on a worker thread through a callback.
//!
//! The backend converts the driver format (RGB32/BGRA or YUY2) to I420, so the
//! rest of the project only deals with one layout. A future NV12 path could
//! skip the conversion, but it would not change this interface.
//!
//! Frames are single-owner: the callback owns the `Frame` and must deinit it.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("capture_types.zig");

pub const DeviceInfo = types.DeviceInfo;
pub const Config = types.Config;
pub const Info = types.Info;
pub const FrameHandler = types.FrameHandler;
pub const freeDevices = types.freeDevices;

const Backend = if (builtin.os.tag == .windows)
    @import("platform/windows_mf.zig")
else
    @import("platform/stub.zig");

pub const Error = error{
    /// No capture backend exists for this platform.
    UnsupportedPlatform,
    /// The requested device id is gone (unplugged, or a stale enumeration).
    NoDevice,
    /// The device cannot produce RGB32 or YUY2.
    UnsupportedFormat,
    /// `start` was called twice without `stop`.
    AlreadyStarted,
    MediaFoundation,
    OutOfMemory,
};

/// Lists capture devices. Free the result with `freeDevices`.
pub fn enumerate(gpa: std.mem.Allocator) Error![]DeviceInfo {
    return Backend.enumerate(gpa);
}

/// An open capture device. `deinit` releases everything, including a running
/// capture thread.
pub const Capture = struct {
    inner: Backend.Capture,

    pub fn open(gpa: std.mem.Allocator, device_id: []const u8, config: Config) Error!Capture {
        return .{ .inner = try Backend.Capture.open(gpa, device_id, config) };
    }

    /// The size, frame rate and driver format the device actually chose.
    pub fn info(self: *const Capture) Info {
        return self.inner.getInfo();
    }

    /// Starts delivering frames on a new thread. `handler` must deinit each
    /// frame it receives.
    pub fn start(self: *Capture, handler: FrameHandler, user: ?*anyopaque) !void {
        return self.inner.start(handler, user);
    }

    /// Stops the worker thread and waits for it. Safe to call when not started.
    pub fn stop(self: *Capture) void {
        self.inner.stop();
    }

    pub fn deinit(self: *Capture) void {
        self.inner.deinit();
        self.* = undefined;
    }
};
