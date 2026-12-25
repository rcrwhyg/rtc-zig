//! WASAPI backend (Windows, shared mode, event-driven).
//!
//! `wasapi_shim.cpp` owns the COM objects and calls back with interleaved
//! float32. This file adds Zig ownership: device strings, a heap-allocated
//! callback bridge (so moving the `Capture`/`Render` value cannot invalidate
//! the C pointer), and balanced COM init/shutdown.

const std = @import("std");
const types = @import("../io_types.zig");
const format = @import("../format.zig");

const DeviceList = opaque {};

const CaptureCallback = *const fn (
    samples: [*c]const f32,
    frames: c_int,
    channels: c_int,
    qpc_100ns: u64,
    user: ?*anyopaque,
) callconv(.c) void;

const RenderCallback = *const fn (
    samples: [*c]f32,
    frames: c_int,
    channels: c_int,
    user: ?*anyopaque,
) callconv(.c) void;

extern fn rtc_audio_init() c_int;
extern fn rtc_audio_shutdown() void;
extern fn rtc_audio_list_devices(flow: c_int) ?*DeviceList;
extern fn rtc_audio_device_count(list: ?*DeviceList) c_int;
extern fn rtc_audio_device_name(list: ?*DeviceList, index: c_int) [*:0]const u8;
extern fn rtc_audio_device_id(list: ?*DeviceList, index: c_int) [*:0]const u8;
extern fn rtc_audio_device_list_free(list: ?*DeviceList) void;
extern fn rtc_audio_default_id(flow: c_int) ?[*:0]u8;
extern fn rtc_audio_free_string(text: ?[*:0]u8) void;

extern fn rtc_audio_capture_open(
    device_id: ?[*:0]const u8,
    block_ms: c_int,
    out_rate: *c_int,
    out_channels: *c_int,
    out_period_frames: *c_int,
    out_buffer_frames: *c_int,
    error_buffer: [*]u8,
    error_length: c_int,
) ?*anyopaque;
extern fn rtc_audio_capture_start(handle: ?*anyopaque, callback: CaptureCallback, user: ?*anyopaque) c_int;
extern fn rtc_audio_capture_stop(handle: ?*anyopaque) void;
extern fn rtc_audio_capture_close(handle: ?*anyopaque) void;
extern fn rtc_audio_capture_blocks(handle: ?*anyopaque) u64;

extern fn rtc_audio_render_open(
    device_id: ?[*:0]const u8,
    block_ms: c_int,
    out_rate: *c_int,
    out_channels: *c_int,
    out_period_frames: *c_int,
    out_buffer_frames: *c_int,
    error_buffer: [*]u8,
    error_length: c_int,
) ?*anyopaque;
extern fn rtc_audio_render_start(handle: ?*anyopaque, callback: RenderCallback, user: ?*anyopaque) c_int;
extern fn rtc_audio_render_stop(handle: ?*anyopaque) void;
extern fn rtc_audio_render_close(handle: ?*anyopaque) void;
extern fn rtc_audio_render_blocks(handle: ?*anyopaque) u64;
extern fn rtc_audio_render_frames(handle: ?*anyopaque) u64;
extern fn rtc_audio_render_glitches(handle: ?*anyopaque) u64;

var shared_error: [256]u8 = @splat(0);

pub fn lastError() []const u8 {
    return std.mem.sliceTo(&shared_error, 0);
}

fn init() !void {
    if (rtc_audio_init() != 0) return error.AudioInitFailed;
}

fn shutdown() void {
    rtc_audio_shutdown();
}

pub fn enumerate(gpa: std.mem.Allocator, flow: types.Flow) ![]types.DeviceInfo {
    try init();
    defer shutdown();

    const list = rtc_audio_list_devices(@backingInt(flow)) orelse return error.DeviceEnumerationFailed;
    defer rtc_audio_device_list_free(list);

    const count = rtc_audio_device_count(list);
    if (count < 0) return error.DeviceEnumerationFailed;

    var devices: std.ArrayList(types.DeviceInfo) = .empty;
    errdefer {
        for (devices.items) |*device| device.deinit(gpa);
        devices.deinit(gpa);
    }

    var index: c_int = 0;
    while (index < count) : (index += 1) {
        const name = try gpa.dupe(u8, std.mem.span(rtc_audio_device_name(list, index)));
        errdefer gpa.free(name);
        const id = try gpa.dupe(u8, std.mem.span(rtc_audio_device_id(list, index)));
        try devices.append(gpa, .{ .id = id, .name = name });
    }
    return devices.toOwnedSlice(gpa);
}

pub fn defaultId(gpa: std.mem.Allocator, flow: types.Flow) !?[]u8 {
    try init();
    defer shutdown();

    const text = rtc_audio_default_id(@backingInt(flow)) orelse return null;
    defer rtc_audio_free_string(text);
    return try gpa.dupe(u8, std.mem.span(text));
}

const CaptureBridge = struct {
    handler: types.CaptureHandler,
    info: types.Info,
    user: ?*anyopaque,
};

fn captureTrampoline(
    samples: [*c]const f32,
    frames: c_int,
    channels: c_int,
    qpc_100ns: u64,
    user: ?*anyopaque,
) callconv(.c) void {
    const bridge: *CaptureBridge = @ptrCast(@alignCast(user.?));
    if (frames <= 0 or channels <= 0) return;
    const count = @as(usize, @intCast(frames)) * @as(usize, @intCast(channels));
    bridge.handler(samples[0..count], bridge.info, qpc_100ns, bridge.user);
}

pub const Capture = struct {
    gpa: std.mem.Allocator,
    handle: *anyopaque,
    info: types.Info,
    bridge: ?*CaptureBridge = null,

    pub fn open(gpa: std.mem.Allocator, device_id: ?[]const u8, config: types.CaptureConfig) !Capture {
        try init();
        errdefer shutdown();

        const id_z = if (device_id) |id| blk: {
            const buffer = try gpa.allocSentinel(u8, id.len, 0);
            @memcpy(buffer, id);
            break :blk buffer;
        } else null;
        defer if (id_z) |buffer| gpa.free(buffer);

        var rate: c_int = 0;
        var channels: c_int = 0;
        var period_frames: c_int = 0;
        var buffer_frames: c_int = 0;
        @memset(shared_error[0..], 0);

        const handle = rtc_audio_capture_open(
            if (id_z) |buffer| buffer.ptr else null,
            @intCast(config.block_ms),
            &rate,
            &channels,
            &period_frames,
            &buffer_frames,
            &shared_error,
            shared_error.len,
        ) orelse return error.DeviceOpenFailed;

        if (rate <= 0 or channels <= 0) {
            rtc_audio_capture_close(handle);
            return error.DeviceOpenFailed;
        }

        return .{
            .gpa = gpa,
            .handle = handle,
            .info = .{
                .format = .{
                    .sample_rate = @intCast(rate),
                    .channels = @intCast(channels),
                    .sample_format = .f32,
                },
                .block_frames = @intCast(period_frames),
                .buffer_frames = @intCast(buffer_frames),
            },
        };
    }

    pub fn start(self: *Capture, handler: types.CaptureHandler, user: ?*anyopaque) !void {
        if (self.bridge != null) return error.AlreadyStarted;

        const bridge = try self.gpa.create(CaptureBridge);
        bridge.* = .{ .handler = handler, .info = self.info, .user = user };
        if (rtc_audio_capture_start(self.handle, captureTrampoline, bridge) != 0) {
            self.gpa.destroy(bridge);
            return error.StartFailed;
        }
        self.bridge = bridge;
    }

    pub fn stop(self: *Capture) void {
        rtc_audio_capture_stop(self.handle);
        if (self.bridge) |bridge| {
            self.gpa.destroy(bridge);
            self.bridge = null;
        }
    }

    pub fn blocks(self: *Capture) u64 {
        return rtc_audio_capture_blocks(self.handle);
    }

    pub fn deinit(self: *Capture) void {
        self.stop();
        rtc_audio_capture_close(self.handle);
        shutdown();
        self.* = undefined;
    }
};

const RenderBridge = struct {
    handler: types.RenderHandler,
    info: types.Info,
    user: ?*anyopaque,
};

fn renderTrampoline(
    samples: [*c]f32,
    frames: c_int,
    channels: c_int,
    user: ?*anyopaque,
) callconv(.c) void {
    const bridge: *RenderBridge = @ptrCast(@alignCast(user.?));
    if (frames <= 0 or channels <= 0) return;
    const count = @as(usize, @intCast(frames)) * @as(usize, @intCast(channels));
    bridge.handler(samples[0..count], bridge.info, bridge.user);
}

pub const Render = struct {
    gpa: std.mem.Allocator,
    handle: *anyopaque,
    info: types.Info,
    bridge: ?*RenderBridge = null,

    pub fn open(gpa: std.mem.Allocator, device_id: ?[]const u8, config: types.RenderConfig) !Render {
        try init();
        errdefer shutdown();

        const id_z = if (device_id) |id| blk: {
            const buffer = try gpa.allocSentinel(u8, id.len, 0);
            @memcpy(buffer, id);
            break :blk buffer;
        } else null;
        defer if (id_z) |buffer| gpa.free(buffer);

        var rate: c_int = 0;
        var channels: c_int = 0;
        var period_frames: c_int = 0;
        var buffer_frames: c_int = 0;
        @memset(shared_error[0..], 0);

        const handle = rtc_audio_render_open(
            if (id_z) |buffer| buffer.ptr else null,
            @intCast(config.block_ms),
            &rate,
            &channels,
            &period_frames,
            &buffer_frames,
            &shared_error,
            shared_error.len,
        ) orelse return error.DeviceOpenFailed;

        if (rate <= 0 or channels <= 0) {
            rtc_audio_render_close(handle);
            return error.DeviceOpenFailed;
        }

        return .{
            .gpa = gpa,
            .handle = handle,
            .info = .{
                .format = .{
                    .sample_rate = @intCast(rate),
                    .channels = @intCast(channels),
                    .sample_format = .f32,
                },
                .block_frames = @intCast(period_frames),
                .buffer_frames = @intCast(buffer_frames),
            },
        };
    }

    pub fn start(self: *Render, handler: types.RenderHandler, user: ?*anyopaque) !void {
        if (self.bridge != null) return error.AlreadyStarted;

        const bridge = try self.gpa.create(RenderBridge);
        bridge.* = .{ .handler = handler, .info = self.info, .user = user };
        if (rtc_audio_render_start(self.handle, renderTrampoline, bridge) != 0) {
            self.gpa.destroy(bridge);
            return error.StartFailed;
        }
        self.bridge = bridge;
    }

    pub fn stop(self: *Render) void {
        rtc_audio_render_stop(self.handle);
        if (self.bridge) |bridge| {
            self.gpa.destroy(bridge);
            self.bridge = null;
        }
    }

    pub fn blocks(self: *Render) u64 {
        return rtc_audio_render_blocks(self.handle);
    }

    pub fn frames(self: *Render) u64 {
        return rtc_audio_render_frames(self.handle);
    }

    pub fn glitches(self: *Render) u64 {
        return rtc_audio_render_glitches(self.handle);
    }

    pub fn deinit(self: *Render) void {
        self.stop();
        rtc_audio_render_close(self.handle);
        shutdown();
        self.* = undefined;
    }
};
