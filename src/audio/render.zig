//! Audio render interface.
//!
//! The callback fills interleaved float32; the backend keeps the device fed in
//! shared mode. Fill the whole slice, and keep the work short: this runs on the
//! audio engine's clock.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("io_types.zig");

const Backend = if (builtin.os.tag == .windows)
    @import("platform/wasapi.zig")
else
    @import("platform/wasapi_stub.zig");

pub const Info = types.Info;
pub const Config = types.RenderConfig;
pub const Handler = types.RenderHandler;

pub fn lastError() []const u8 {
    return Backend.lastError();
}

pub const Render = struct {
    inner: Backend.Render,

    /// `device_id` null means the system default render endpoint.
    pub fn open(gpa: std.mem.Allocator, device_id: ?[]const u8, config: Config) !Render {
        return .{ .inner = try Backend.Render.open(gpa, device_id, config) };
    }

    pub fn info(self: *const Render) Info {
        return self.inner.info;
    }

    pub fn start(self: *Render, handler: Handler, user: ?*anyopaque) !void {
        return self.inner.start(handler, user);
    }

    pub fn stop(self: *Render) void {
        self.inner.stop();
    }

    /// Callbacks delivered since `start`. Read after `stop`.
    pub fn blocks(self: *Render) u64 {
        return self.inner.blocks();
    }

    /// Frames handed to the device since `start`. Read after `stop`.
    pub fn frames(self: *Render) u64 {
        return self.inner.frames();
    }

    /// Callbacks separated by more than two buffer durations.
    pub fn glitches(self: *Render) u64 {
        return self.inner.glitches();
    }

    pub fn deinit(self: *Render) void {
        self.inner.deinit();
        self.* = undefined;
    }
};
