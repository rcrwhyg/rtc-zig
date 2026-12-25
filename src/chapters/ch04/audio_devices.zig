//! Audio device enumeration for the directory topics 4.2/4.3.
//!
//! Provenance: reference-source (`davidapp/rtcbook/ch04/02_AudioDevice_mac` and
//! `_ios` enumerate devices only) + project-original Windows WASAPI backend.
//!
//! Capture and render endpoints are listed separately; the default endpoint
//! for each flow is marked. WASAPI shared mode uses the system mix format, so
//! the actual rate/channels are shown when a lesson opens a device.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const device = @import("../../audio/device.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    try listFlow(ctx, .capture, "capture");
    try ctx.stdout.writeAll("\n");
    try listFlow(ctx, .render, "render");
}

fn listFlow(ctx: Context, flow: device.Flow, label: []const u8) !void {
    const devices = device.enumerate(ctx.gpa, flow) catch |err| {
        try ctx.stdout.print("{s}: cannot enumerate ({s})\n", .{ label, @errorName(err) });
        if (err == error.UnsupportedPlatform) {
            try ctx.stdout.writeAll("  audio devices are only implemented on Windows (WASAPI)\n");
        } else {
            try ctx.stdout.print("  {s}\n", .{device.lastError()});
        }
        return;
    };
    defer device.freeDevices(ctx.gpa, devices);

    try ctx.stdout.print("{s} devices: {d}\n", .{ label, devices.len });
    for (devices, 0..) |info, index| {
        try ctx.stdout.print("  [{d}] {s}\n", .{ index, info.name });
        try ctx.stdout.print("      id: {s}\n", .{info.id});
    }
    if (devices.len == 0) return;

    const default_id = device.defaultId(ctx.gpa, flow) catch null;
    defer if (default_id) |id| ctx.gpa.free(id);
    if (default_id) |id| {
        var name: []const u8 = "(unknown name)";
        for (devices) |info| {
            if (std.mem.eql(u8, info.id, id)) {
                name = info.name;
                break;
            }
        }
        try ctx.stdout.print("default: {s}\n", .{name});
    } else {
        try ctx.stdout.writeAll("default: none\n");
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\List audio capture and render devices and mark the default endpoint.
        \\
        \\Usage:
        \\  rtc-zig run ch04/02_audio_devices
        \\
    );
}
