//! Capture device enumeration (book ch02 / 2.2, upstream
//! `ch02/02_CaptureDevice`).
//!
//! Upstream lists devices through DirectShow and opens a settings dialog. This
//! lesson prints the same information and can negotiate one device with
//! `--open` to show what the driver actually agreed to.
//!
//!   rtc-zig run ch02/02_capture_devices
//!   rtc-zig run ch02/02_capture_devices -- --open 0
//!
//! Capturing frames is `ch02/03_capture_frames`.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const capture = @import("../../video/capture.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const devices = capture.enumerate(ctx.gpa) catch |err| {
        try ctx.stdout.print("cannot enumerate capture devices: {s}\n", .{@errorName(err)});
        switch (err) {
            error.UnsupportedPlatform => try ctx.stdout.writeAll(
                "this platform has no capture backend yet; Windows uses Media Foundation\n",
            ),
            else => try ctx.stdout.writeAll(
                "check that the Media Foundation services are enabled and a camera is connected\n",
            ),
        }
        return;
    };
    defer capture.freeDevices(ctx.gpa, devices);

    try ctx.stdout.print("capture devices: {d}\n", .{devices.len});
    for (devices, 0..) |device, index| {
        try ctx.stdout.print("  [{d}] {s}\n", .{ index, device.name });
        try ctx.stdout.print("      id: {s}\n", .{device.id});
    }

    if (devices.len == 0) {
        try ctx.stdout.writeAll(
            "no video capture devices found (a laptop cover or privacy switch can hide the camera)\n",
        );
        return;
    }

    const open_text = args.value(argv, "--open") orelse return;
    const index = std.fmt.parseInt(usize, open_text, 10) catch {
        try ctx.stdout.print("--open expects an index, got '{s}'\n", .{open_text});
        return;
    };
    if (index >= devices.len) {
        try ctx.stdout.print("index {d} is out of range (0..{d})\n", .{ index, devices.len - 1 });
        return;
    }

    var device = try capture.Capture.open(ctx.gpa, devices[index].id, .{
        .width = try args.u32Value(argv, "--width", 640),
        .height = try args.u32Value(argv, "--height", 480),
        .fps = try args.u32Value(argv, "--fps", 30),
    });
    defer device.deinit();

    const info = device.info();
    try ctx.stdout.print("\nopened [{d}] {s}\n", .{ index, devices[index].name });
    try ctx.stdout.print(
        "negotiated: {d}x{d} @ {d} fps, driver format {s}, output i420\n",
        .{ info.width, info.height, info.fps, @tagName(info.source_format) },
    );
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Usage: rtc-zig run ch02/02_capture_devices [options]
        \\
        \\  --open <index>   Also open that device and print the negotiated format
        \\  --width <n>      Requested width (default 640)
        \\  --height <n>     Requested height (default 480)
        \\  --fps <n>        Requested frame rate (default 30)
        \\
    );
}
