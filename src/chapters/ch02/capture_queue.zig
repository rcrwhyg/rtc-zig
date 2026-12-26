//! Capture pipeline: producer -> bounded queue -> consumer (TOC ch02 / 2.4
//! and the bridge to ch03's render queue).
//!
//! Upstream's `04_*Capture` samples pull frames with a timer and paint them
//! into a window. There is no window here, so the lesson keeps the part that
//! matters for real-time video: the capture callback is the producer, a
//! bounded `RenderQueue` absorbs bursts, and a consumer runs at a fixed render
//! rate. When the consumer falls behind, the drop policy decides what to throw
//! away instead of letting latency grow.
//!
//! Two modes:
//!
//!   rtc-zig run ch02/04_capture_queue -- --synthetic --source-fps 60 --render-fps 30 --render-ms 20
//!   rtc-zig run ch02/04_capture_queue -- --device 0 --seconds 3 --render-ms 50
//!
//! Synthetic mode needs no camera, so the timing behaviour can be checked on
//! any machine. Camera mode overwrites the driver timestamp with a monotonic
//! reading at callback time, because Media Foundation's timestamps are relative
//! to the stream and cannot be compared with the local clock.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const capture = @import("../../video/capture.zig");
const ppm = @import("../../video/ppm.zig");
const render = @import("../../video/render_queue.zig");
const time = @import("../../common/time.zig");
const Frame = @import("../../video/frame.zig").Frame;

const Producer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    queue: *render.RenderQueue,
    width: u32,
    height: u32,
    source_fps: u32,
    running: std.atomic.Value(bool) = .init(true),
    /// Only the producer thread writes this; read after it has been joined.
    attempts: usize = 0,

    fn submit(self: *Producer, frame: Frame) void {
        var owned = frame;
        // Driver timestamps are stream-relative; replace with our clock so the
        // consumer can measure end-to-end latency.
        owned.pts = time.monotonic(self.io).raw;
        self.queue.push(self.io, owned) catch {};
        self.attempts += 1;
    }

    fn onCameraFrame(frame: Frame, user: ?*anyopaque) void {
        const self: *Producer = @ptrCast(@alignCast(user.?));
        self.submit(frame);
    }

    fn syntheticLoop(self: *Producer) void {
        var pacer = render.Pacer.init(self.io, self.source_fps);
        var index: usize = 0;
        while (self.running.load(.acquire)) {
            pacer.wait(self.io) catch break;
            if (!self.running.load(.acquire)) break;

            var frame = Frame.initBlank(self.gpa, self.width, self.height, .i420) catch break;
            const planes = frame.planesMut() catch {
                frame.deinit();
                break;
            };
            @memset(planes.y.data, @intCast(index % 256));
            @memset(planes.u.data, 128);
            @memset(planes.v.data, 128);

            self.submit(frame);
            index += 1;
        }
    }
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const synthetic = args.flag(argv, "--synthetic");
    const seconds = try args.u64Value(argv, "--seconds", 3);
    const width = try args.u32Value(argv, "--width", 640);
    const height = try args.u32Value(argv, "--height", 480);
    const source_fps = try args.u32Value(argv, "--source-fps", 60);
    const render_fps = try args.u32Value(argv, "--render-fps", 30);
    const render_ms = try args.u32Value(argv, "--render-ms", 0);
    const capacity = try args.u32Value(argv, "--capacity", 4);
    const device_index = try args.u32Value(argv, "--device", 0);
    const save_at = try args.u32Value(argv, "--save-at", 5);
    const out_path = args.value(argv, "--out");

    if (render_fps == 0) {
        try ctx.stdout.writeAll("render fps must be greater than zero\n");
        return;
    }
    if (capacity == 0) {
        try ctx.stdout.writeAll("queue capacity must be greater than zero\n");
        return;
    }

    const policy: render.DropPolicy = if (args.value(argv, "--policy")) |name| blk: {
        if (std.mem.eql(u8, name, "oldest")) break :blk .oldest;
        if (std.mem.eql(u8, name, "newest")) break :blk .newest;
        try ctx.stdout.print("unknown policy '{s}', expected oldest or newest\n", .{name});
        return;
    } else .oldest;

    var queue = try render.RenderQueue.init(ctx.gpa, capacity, policy);
    defer queue.deinit(ctx.io);

    var producer: Producer = .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .queue = &queue,
        .width = width,
        .height = height,
        .source_fps = source_fps,
    };

    var device: ?capture.Capture = null;
    var producer_thread: ?std.Thread = null;

    defer {
        producer.running.store(false, .release);
        if (producer_thread) |thread| thread.join();
        if (device) |*open_device| open_device.stop();
    }

    if (synthetic) {
        try ctx.stdout.print(
            "mode    : synthetic {d}x{d} @ {d} fps\nqueue   : capacity {d}, policy {s}\n",
            .{ width, height, source_fps, capacity, @tagName(policy) },
        );
        producer_thread = try std.Thread.spawn(.{}, Producer.syntheticLoop, .{&producer});
    } else {
        const devices = capture.enumerate(ctx.gpa) catch |err| {
            try ctx.stdout.print("capture unavailable: {s}\n", .{@errorName(err)});
            return;
        };
        defer capture.freeDevices(ctx.gpa, devices);

        if (devices.len == 0) {
            try ctx.stdout.writeAll(
                "no video capture devices found; try --synthetic to run the pipeline without a camera\n",
            );
            return;
        }
        if (device_index >= devices.len) {
            try ctx.stdout.print("device {d} does not exist (found {d})\n", .{ device_index, devices.len });
            return;
        }

        device = capture.Capture.open(ctx.gpa, devices[device_index].id, .{
            .width = width,
            .height = height,
            .fps = source_fps,
        }) catch |err| {
            try ctx.stdout.print(
                "cannot open '{s}': {s}; try --synthetic\n",
                .{ devices[device_index].name, @errorName(err) },
            );
            return;
        };

        const info = device.?.info();
        producer.width = info.width;
        producer.height = info.height;
        producer.source_fps = info.fps;
        try ctx.stdout.print(
            "mode    : camera [{d}] {s}\ndevice  : {d}x{d}, driver reports {d} fps\n",
            .{ device_index, devices[device_index].name, info.width, info.height, info.fps },
        );
        try ctx.stdout.print("queue   : capacity {d}, policy {s}\n", .{ capacity, @tagName(policy) });
        if (device) |*open_device| try open_device.start(Producer.onCameraFrame, &producer);
    }

    try ctx.stdout.print(
        "render  : {d} fps, simulated work {d} ms\ncapture : {d} s\n\n",
        .{ render_fps, render_ms, seconds },
    );
    try ctx.stdout.flush();

    var pacer = render.Pacer.init(ctx.io, render_fps);
    const deadline = time.deadlineIn(ctx.io, @intCast(seconds * 1000));

    var rendered: usize = 0;
    var empty_pops: usize = 0;
    var saved = false;
    var latency_min: i128 = std.math.maxInt(i128);
    var latency_max: i128 = 0;
    var latency_sum: i128 = 0;

    while (deadline.durationTo(time.monotonic(ctx.io)).raw.nanoseconds > 0) {
        try pacer.wait(ctx.io);

        if (queue.tryPop(ctx.io)) |frame_value| {
            var frame = frame_value;
            defer frame.deinit();

            const latency_ns = time.elapsedSince(ctx.io, frame.pts.withClock(.awake)).nanoseconds;
            if (latency_ns < latency_min) latency_min = latency_ns;
            if (latency_ns > latency_max) latency_max = latency_ns;
            latency_sum += latency_ns;

            rendered += 1;
            if (!saved and rendered >= save_at) {
                if (out_path) |path| {
                    ppm.writeI420(ctx.io, ctx.gpa, path, &frame) catch |err| {
                        try ctx.stdout.print("could not save {s}: {s}\n", .{ path, @errorName(err) });
                    };
                }
                saved = true;
            }
        } else {
            empty_pops += 1;
        }

        try time.sleepMilliseconds(ctx.io, render_ms);
    }

    // Stop the producer before reading the counters and closing the queue.
    producer.running.store(false, .release);
    if (producer_thread) |thread| {
        thread.join();
        producer_thread = null;
    }
    if (device) |*open_device| open_device.stop();

    const stats = queue.stats();
    var drained: usize = 0;
    while (queue.tryPop(ctx.io)) |frame_value| {
        var frame = frame_value;
        frame.deinit();
        drained += 1;
    }

    try ctx.stdout.print("\ncaptured: {d} attempts\n", .{producer.attempts});
    try ctx.stdout.print("accepted: {d}\n", .{stats.pushed});
    try ctx.stdout.print(
        "dropped : {d} (oldest {d}, newest {d})\n",
        .{ stats.dropped_oldest + stats.dropped_newest, stats.dropped_oldest, stats.dropped_newest },
    );
    try ctx.stdout.print("queued  : {d} at stop, {d} drained afterwards\n", .{ stats.pending, drained });
    try ctx.stdout.print("rendered: {d}\n", .{rendered});
    try ctx.stdout.print("gaps    : {d} render slots with no frame\n", .{empty_pops});
    try ctx.stdout.print("in flight: {d} peak post reservations\n", .{stats.peak_in_flight});

    if (rendered > 0) {
        const count: i128 = @intCast(rendered);
        const average = @divTrunc(latency_sum, count);
        const min_ms = @divTrunc(latency_min, std.time.ns_per_ms);
        const avg_ms = @divTrunc(average, std.time.ns_per_ms);
        const max_ms = @divTrunc(latency_max, std.time.ns_per_ms);
        const min_frac: u32 = @intCast(@divTrunc(@mod(latency_min, std.time.ns_per_ms), 100_000));
        const avg_frac: u32 = @intCast(@divTrunc(@mod(average, std.time.ns_per_ms), 100_000));
        const max_frac: u32 = @intCast(@divTrunc(@mod(latency_max, std.time.ns_per_ms), 100_000));
        try ctx.stdout.print(
            "latency : min {d}.{d:0>1} ms, avg {d}.{d:0>1} ms, max {d}.{d:0>1} ms\n",
            .{ min_ms, min_frac, avg_ms, avg_frac, max_ms, max_frac },
        );
    }

    if (out_path) |path| {
        if (saved) {
            try ctx.stdout.print("saved   : {s} (rendered frame {d})\n", .{ path, save_at });
        } else {
            try ctx.stdout.writeAll("saved   : no frame reached the save point\n");
        }
    }

    if (producer.attempts == 0) {
        try ctx.stdout.writeAll(
            "no frames arrived; check the camera privacy switch, or use --synthetic\n",
        );
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Usage: rtc-zig run ch02/04_capture_queue [options]
        \\
        \\  --synthetic        Generate frames instead of opening a camera
        \\  --device <index>   Camera index from ch02/02_capture_devices (default 0)
        \\  --seconds <n>      Run duration (default 3)
        \\  --source-fps <n>   Camera request / synthetic rate (default 60)
        \\  --render-fps <n>   Consumer rate (default 30)
        \\  --render-ms <n>    Simulated work per rendered frame (default 0)
        \\  --capacity <n>     Queue bound (default 4)
        \\  --policy <p>       oldest or newest (default oldest)
        \\  --width <n>        Frame width (default 640)
        \\  --height <n>       Frame height (default 480)
        \\  --out <path>       Save one rendered frame as PPM
        \\  --save-at <n>      Which rendered frame to save (default 5)
        \\
    );
}
