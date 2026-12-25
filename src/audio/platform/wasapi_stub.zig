//! Audio device backend for platforms without WASAPI yet.

const std = @import("std");
const types = @import("../io_types.zig");

pub fn lastError() []const u8 {
    return "audio devices are only implemented on Windows";
}

pub fn enumerate(gpa: std.mem.Allocator, flow: types.Flow) ![]types.DeviceInfo {
    _ = gpa;
    _ = flow;
    return error.UnsupportedPlatform;
}

pub fn defaultId(gpa: std.mem.Allocator, flow: types.Flow) !?[]u8 {
    _ = gpa;
    _ = flow;
    return error.UnsupportedPlatform;
}

pub const Capture = struct {
    info: types.Info,

    pub fn open(gpa: std.mem.Allocator, device_id: ?[]const u8, config: types.CaptureConfig) !Capture {
        _ = gpa;
        _ = device_id;
        _ = config;
        return error.UnsupportedPlatform;
    }

    pub fn start(self: *Capture, handler: types.CaptureHandler, user: ?*anyopaque) !void {
        _ = self;
        _ = handler;
        _ = user;
        return error.UnsupportedPlatform;
    }

    pub fn stop(self: *Capture) void {
        _ = self;
    }

    pub fn blocks(self: *Capture) u64 {
        _ = self;
        return 0;
    }

    pub fn deinit(self: *Capture) void {
        _ = self;
    }
};

pub const Render = struct {
    info: types.Info,

    pub fn open(gpa: std.mem.Allocator, device_id: ?[]const u8, config: types.RenderConfig) !Render {
        _ = gpa;
        _ = device_id;
        _ = config;
        return error.UnsupportedPlatform;
    }

    pub fn start(self: *Render, handler: types.RenderHandler, user: ?*anyopaque) !void {
        _ = self;
        _ = handler;
        _ = user;
        return error.UnsupportedPlatform;
    }

    pub fn stop(self: *Render) void {
        _ = self;
    }

    pub fn blocks(self: *Render) u64 {
        _ = self;
        return 0;
    }

    pub fn frames(self: *Render) u64 {
        _ = self;
        return 0;
    }

    pub fn glitches(self: *Render) u64 {
        _ = self;
        return 0;
    }

    pub fn deinit(self: *Render) void {
        _ = self;
    }
};
