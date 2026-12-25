//! Capture backend for platforms without one yet.
//!
//! The interface still compiles everywhere, so lessons and tests can be built
//! on macOS/Linux; opening a device returns `error.UnsupportedPlatform`.

const std = @import("std");
const types = @import("../capture_types.zig");

pub fn enumerate(gpa: std.mem.Allocator) ![]types.DeviceInfo {
    _ = gpa;
    return error.UnsupportedPlatform;
}

pub const Capture = struct {
    pub fn open(gpa: std.mem.Allocator, device_id: []const u8, config: types.Config) !Capture {
        _ = gpa;
        _ = device_id;
        _ = config;
        return error.UnsupportedPlatform;
    }

    pub fn getInfo(self: *const Capture) types.Info {
        _ = self;
        unreachable;
    }

    pub fn start(self: *Capture, handler: types.FrameHandler, user: ?*anyopaque) !void {
        _ = self;
        _ = handler;
        _ = user;
        return error.UnsupportedPlatform;
    }

    pub fn stop(self: *Capture) void {
        _ = self;
    }

    pub fn deinit(self: *Capture) void {
        _ = self;
    }
};
