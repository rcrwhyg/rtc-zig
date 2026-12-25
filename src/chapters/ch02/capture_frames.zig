//! Capture frames for a few seconds (book ch02 / 2.3-2.4, upstream
//! `ch02/03_DSCapture` and `04_DSCapture`).
//!
//! Upstream builds a DirectShow graph, gets YUY2 frames, converts them to
//! I420, and paints a window. Here the backend already hands over I420: the
//! lesson measures the frame rate and saves one frame as PPM (plus raw I420
//! with `--raw`) so the result can be checked without a GUI. The frame is
//! taken after a few warm-up frames because cameras start dark while auto
//! exposure settles.
//!
//!   rtc-zig run ch02/03_capture_frames
//!   rtc-zig run ch02/03_capture_frames -- --device 0 --seconds 3 --out frame.ppm --raw frame.i420
//!
//! If there is no camera, the lesson says so and exits successfully.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const capture = @import("../../video/capture.zig");
const ppm = @import("../../video/ppm.zig");
const time = @import("../../common/time.zig");
const Frame = @import("../../video/frame.zig").Frame;

const Sink = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    ppm_path: []const u8,
    raw_path: ?[]const u8,
    save_at: usize,

    frames: usize = 0,
    bytes: usize = 0,
    saved: bool = false,
    write_error: ?[]const u8 = null,
    first_pts_ns: i128 = 0,
    last_pts_ns: i128 = 0,

    fn onFrame(frame: Frame, user: ?*anyopaque) void {
        const self: *Sink = @ptrCast(@alignCast(user.?));
        var owned = frame;
        defer owned.deinit();

        self.frames += 1;
        self.bytes += owned.byteSize();
        if (self.frames == 1) {
            self.first_pts_ns = owned.pts.nanoseconds;
        }
        self.last_pts_ns = owned.pts.nanoseconds;

        if (self.frames < self.save_at) return;
        if (self.saved) return;
        self.saved = true;
        self.save(&owned) catch |err| {
            self.write_error = @errorName(err);
        };
    }

    fn save(self: *Sink, frame: *const Frame) !void {
        try ppm.writeI420(self.io, self.gpa, self.ppm_path, frame);

        if (self.raw_path) |path| {
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = frame.bytes() });
        }
    }
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const device_index = try args.u32Value(argv, "--device", 0);
    const seconds = try args.u64Value(argv, "--seconds", 3);
    const out_path = args.value(argv, "--out") orelse "frame.ppm";
    const raw_path = args.value(argv, "--raw");
    const save_at = try args.u32Value(argv, "--save-at", 5);
    const width = try args.u32Value(argv, "--width", 640);
    const height = try args.u32Value(argv, "--height", 480);
    const fps = try args.u32Value(argv, "--fps", 30);

    const devices = capture.enumerate(ctx.gpa) catch |err| {
        try ctx.stdout.print("capture unavailable: {s}\n", .{@errorName(err)});
        return;
    };
    defer capture.freeDevices(ctx.gpa, devices);

    if (devices.len == 0) {
        try ctx.stdout.writeAll("no video capture devices found; nothing to capture\n");
        return;
    }
    if (device_index >= devices.len) {
        try ctx.stdout.print(
            "device {d} does not exist (found {d})\n",
            .{ device_index, devices.len },
        );
        return;
    }

    var device = capture.Capture.open(ctx.gpa, devices[device_index].id, .{
        .width = width,
        .height = height,
        .fps = fps,
    }) catch |err| {
        try ctx.stdout.print("cannot open '{s}': {s}\n", .{ devices[device_index].name, @errorName(err) });
        try ctx.stdout.writeAll(
            "the camera may be in use by another application, or the privacy setting may block it\n",
        );
        return;
    };
    defer device.deinit();

    const info = device.info();
    try ctx.stdout.print(
        "device  : [{d}] {s}\nformat  : {d}x{d} @ {d} fps, driver {s} -> i420\n",
        .{ device_index, devices[device_index].name, info.width, info.height, info.fps, @tagName(info.source_format) },
    );
    try ctx.stdout.print("capture : {d} s\n", .{seconds});
    try ctx.stdout.flush();

    var sink: Sink = .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .ppm_path = out_path,
        .raw_path = raw_path,
        .save_at = save_at,
    };

    var watch = time.Stopwatch.start(ctx.io);
    try device.start(Sink.onFrame, &sink);
    try time.sleepMilliseconds(ctx.io, @intCast(seconds * 1000));
    device.stop();

    const elapsed_ms = watch.elapsedMilliseconds(ctx.io);
    try ctx.stdout.print("\nframes  : {d}\n", .{sink.frames});
    try ctx.stdout.print("elapsed : {d} ms\n", .{elapsed_ms});
    if (elapsed_ms > 0) {
        const tenths: u64 = @intCast(@as(u128, sink.frames) * 10_000 / @as(u64, @intCast(elapsed_ms)));
        try ctx.stdout.print("rate    : {d}.{d:0>1} fps\n", .{ tenths / 10, tenths % 10 });
    }
    try ctx.stdout.print("payload : {d} bytes\n", .{sink.bytes});

    if (sink.frames > 1) {
        const pts_delta_ns = sink.last_pts_ns - sink.first_pts_ns;
        if (pts_delta_ns > 0) {
            const pts_fps = @as(u128, sink.frames - 1) * std.time.ns_per_s / @as(u128, @intCast(pts_delta_ns));
            try ctx.stdout.print("pts rate: {d} fps (driver timestamps)\n", .{pts_fps});
        }
    }

    if (sink.write_error) |name| {
        try ctx.stdout.print("could not save the first frame: {s}\n", .{name});
    } else if (sink.saved) {
        try ctx.stdout.print("saved   : {s} (frame {d})\n", .{ out_path, save_at });
        if (raw_path) |path| try ctx.stdout.print("saved   : {s} (raw i420)\n", .{path});
    }

    if (sink.frames == 0) {
        try ctx.stdout.writeAll(
            "no frames arrived. Check the camera privacy switch and whether another app owns the device.\n",
        );
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Usage: rtc-zig run ch02/03_capture_frames [options]
        \\
        \\  --device <index>  Device index from ch02/02_capture_devices (default 0)
        \\  --seconds <n>     Capture duration (default 3)
        \\  --width <n>       Requested width (default 640)
        \\  --height <n>      Requested height (default 480)
        \\  --fps <n>         Requested frame rate (default 30)
        \\  --out <path>      PPM for one frame (default frame.ppm)
        \\  --save-at <n>     Save the n-th frame; skips warm-up frames (default 5)
        \\  --raw <path>      Also save that frame as raw I420
        \\
    );
}
