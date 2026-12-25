//! Audio capture interface.
//!
//! WASAPI shared mode delivers float32 at the system mix rate and channel
//! count. The backend does not resample; use `audio/resample.zig` if a lesson
//! needs another rate.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("io_types.zig");

const Backend = if (builtin.os.tag == .windows)
    @import("platform/wasapi.zig")
else
    @import("platform/wasapi_stub.zig");

pub const Info = types.Info;
pub const Config = types.CaptureConfig;
pub const Handler = types.CaptureHandler;

pub fn lastError() []const u8 {
    return Backend.lastError();
}

pub const Capture = struct {
    inner: Backend.Capture,

    /// `device_id` null means the system default capture endpoint.
    pub fn open(gpa: std.mem.Allocator, device_id: ?[]const u8, config: Config) !Capture {
        return .{ .inner = try Backend.Capture.open(gpa, device_id, config) };
    }

    pub fn info(self: *const Capture) Info {
        return self.inner.info;
    }

    pub fn start(self: *Capture, handler: Handler, user: ?*anyopaque) !void {
        return self.inner.start(handler, user);
    }

    pub fn stop(self: *Capture) void {
        self.inner.stop();
    }

    /// Callbacks delivered since `start`. Read after `stop`.
    pub fn blocks(self: *Capture) u64 {
        return self.inner.blocks();
    }

    pub fn deinit(self: *Capture) void {
        self.inner.deinit();
        self.* = undefined;
    }
};
