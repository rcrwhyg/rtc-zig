//! Audio device enumeration and selection.
//!
//! Flow is explicit: a capture endpoint and a render endpoint are different
//! devices even when they belong to the same headset.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("io_types.zig");

const Backend = if (builtin.os.tag == .windows)
    @import("platform/wasapi.zig")
else
    @import("platform/wasapi_stub.zig");

pub const Flow = types.Flow;
pub const DeviceInfo = types.DeviceInfo;
pub const freeDevices = types.freeDevices;

pub fn enumerate(gpa: std.mem.Allocator, flow: Flow) ![]DeviceInfo {
    return Backend.enumerate(gpa, flow);
}

/// The system default endpoint for this flow, if one exists.
pub fn defaultId(gpa: std.mem.Allocator, flow: Flow) !?[]u8 {
    return Backend.defaultId(gpa, flow);
}

/// The default endpoint with its friendly name. Caller frees with `deinit`.
pub fn defaultDevice(gpa: std.mem.Allocator, flow: Flow) !?DeviceInfo {
    const id = try defaultId(gpa, flow) orelse return null;
    errdefer gpa.free(id);

    const devices = try enumerate(gpa, flow);
    defer freeDevices(gpa, devices);

    for (devices) |device| {
        if (std.mem.eql(u8, device.id, id)) {
            return .{
                .id = id,
                .name = try gpa.dupe(u8, device.name),
            };
        }
    }
    return .{ .id = id, .name = try gpa.dupe(u8, "") };
}

/// Last platform error from an open/enumerate call.
pub fn lastError() []const u8 {
    return Backend.lastError();
}
