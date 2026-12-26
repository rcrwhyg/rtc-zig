//! Render queue lesson (TOC ch03 / 3.1; upstream `ch03/01_RenderQueue`).
//!
//! The C++ sample pushes decoded frames into a queue and a render thread draws
//! them into a window. There is no window here, so the lesson keeps the part
//! that matters for real-time video: what happens when frames arrive faster
//! than they can be shown.
//!
//! A producer thread pushes paced frames into a bounded queue; the main thread
//! pops them at the render rate. Run it and watch the numbers:
//!
//!   rtc-zig run ch03/01_render_queue
//!   rtc-zig run ch03/01_render_queue -- --source-fps 60 --render-fps 30 --seconds 3
//!   rtc-zig run ch03/01_render_queue -- --policy newest --capacity 2
//!
//! The point of the demonstration: without a bound, a slow consumer turns the
//! queue into a growing delay. With a bound and a drop policy, latency stays
//! flat and the extra frames are discarded instead of remembered.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const time = @import("../../common/time.zig");
const frame_mod = @import("../../video/frame.zig");
const render = @import("../../video/render_queue.zig");

const frame_width: u32 = 64;
const frame_height: u32 = 48;

const Producer = struct {
    queue: *render.RenderQueue,
    io: std.Io,
    gpa: std.mem.Allocator,
    source_fps: u32,
    total: usize,
    produced: usize = 0,
    done: std.atomic.Value(bool) = .init(false),
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const capacity = try args.u32Value(argv, "--capacity", 4);
    const source_fps = try args.u32Value(argv, "--source-fps", 60);
    const render_fps = try args.u32Value(argv, "--render-fps", 30);
    const seconds = try args.u64Value(argv, "--seconds", 2);

    const policy: render.DropPolicy = if (args.value(argv, "--policy")) |name| blk: {
        if (std.mem.eql(u8, name, "oldest")) break :blk .oldest;
        if (std.mem.eql(u8, name, "newest")) break :blk .newest;
        try ctx.stdout.print("unknown policy '{s}', expected oldest or newest\n", .{name});
        return;
    } else .oldest;

    if (source_fps == 0 or render_fps == 0) {
        try ctx.stdout.writeAll("frame rates must be greater than zero\n");
        return;
    }

    const total: usize = @as(usize, source_fps) * @as(usize, @intCast(seconds));
    if (total == 0) {
        try ctx.stdout.writeAll("nothing to do: total frames is zero\n");
        return;
    }

    try ctx.stdout.print(
        "config    : queue {d}, source {d} fps, render {d} fps, policy {s}, {d} s\n",
        .{ capacity, source_fps, render_fps, @tagName(policy), seconds },
    );
    try ctx.stdout.flush();

    var queue = try render.RenderQueue.init(ctx.gpa, capacity, policy);
    defer queue.deinit(ctx.io);

    var producer: Producer = .{
        .queue = &queue,
        .io = ctx.io,
        .gpa = ctx.gpa,
        .source_fps = source_fps,
        .total = total,
    };

    const started = time.Stopwatch.start(ctx.io);
    const thread = try std.Thread.spawn(.{}, produce, .{&producer});

    var rendered: usize = 0;
    var latency_sum: i96 = 0;
    var latency_max: i96 = 0;

    var pacer = render.Pacer.init(ctx.io, render_fps);
    while (!producer.done.load(.acquire)) {
        pacer.wait(ctx.io) catch break;
        const maybe_frame = queue.tryPop(ctx.io);
        if (maybe_frame) |frame_value| {
            var frame = frame_value;
            const latency = time.elapsedSince(ctx.io, frame.pts.withClock(.awake)).nanoseconds;
            latency_sum += latency;
            latency_max = @max(latency_max, latency);
            frame.deinit();
            rendered += 1;
        }
    }

    // Stop the producer, then take whatever is still buffered.
    queue.close(ctx.io);
    thread.join();

    while (queue.tryPop(ctx.io)) |frame_value| {
        var frame = frame_value;
        frame.deinit();
        rendered += 1;
    }

    const elapsed_ms = started.elapsedMilliseconds(ctx.io);
    const stats = queue.stats();
    const dropped = stats.dropped_oldest + stats.dropped_newest;

    try ctx.stdout.print("duration  : {d} ms\n", .{elapsed_ms});
    try ctx.stdout.print("produced  : {d} frames ({d:.1} fps)\n", .{
        producer.produced,
        perSecond(producer.produced, elapsed_ms),
    });
    try ctx.stdout.print("rendered  : {d} frames ({d:.1} fps)\n", .{
        rendered,
        perSecond(rendered, elapsed_ms),
    });
    try ctx.stdout.print("dropped   : {d} (oldest {d}, newest {d})\n", .{
        dropped,
        stats.dropped_oldest,
        stats.dropped_newest,
    });
    try ctx.stdout.print("in flight: {d} peak post reservations (capacity {d})\n", .{ stats.peak_in_flight, capacity });

    if (rendered == 0) {
        try ctx.stdout.writeAll("latency   : n/a\n");
    } else {
        const mean_ms = @as(f64, @floatFromInt(latency_sum)) /
            @as(f64, @floatFromInt(rendered)) / @as(f64, std.time.ns_per_ms);
        try ctx.stdout.print("latency   : mean {d:.1} ms, max {d:.1} ms\n", .{
            mean_ms,
            @as(f64, @floatFromInt(latency_max)) / @as(f64, std.time.ns_per_ms),
        });
    }

    try ctx.stdout.writeAll(
        "\nWithout a bound this queue would grow until memory ran out, while\n" ++
            "latency climbed. Dropping the oldest frame keeps the delay flat.\n",
    );
}

fn produce(producer: *Producer) void {
    var pacer = render.Pacer.init(producer.io, producer.source_fps);
    var index: usize = 0;

    while (index < producer.total) : (index += 1) {
        pacer.wait(producer.io) catch break;

        var frame = frame_mod.Frame.initBlank(
            producer.gpa,
            frame_width,
            frame_height,
            .i420,
        ) catch break;

        // The marker would expose duplicates or reordering if frames were
        // printed; the counters are enough for this lesson.
        frame.bytesMut()[0] = @intCast(index % 256);
        frame.pts = time.monotonic(producer.io).raw;

        producer.queue.push(producer.io, frame) catch |err| switch (err) {
            // `push` already released the frame on both of these paths.
            error.Closed, error.InvalidCapacity => break,
        };

        producer.produced += 1;
    }

    producer.done.store(true, .release);
}

fn perSecond(count: usize, elapsed_ms: i64) f64 {
    if (elapsed_ms <= 0) return 0;
    return @as(f64, @floatFromInt(count)) * 1000.0 / @as(f64, @floatFromInt(elapsed_ms));
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Render queue: a bounded queue with a drop policy and paced rendering.
        \\Reference: davidapp/rtcbook/ch03/01_RenderQueue, davidapp/rtcbook/Common/Video/DRenderQueue.cc
        \\
        \\Usage:
        \\  rtc-zig run ch03/01_render_queue [options]
        \\
        \\Options:
        \\  --capacity <n>     queue slots (default 4)
        \\  --source-fps <n>   producer rate (default 60)
        \\  --render-fps <n>   consumer rate (default 30)
        \\  --seconds <n>      run time (default 2)
        \\  --policy <p>       oldest or newest (default oldest)
        \\
        \\Set source and render rates equal to see zero drops; make the renderer
        \\slower to watch the queue fill and the drop counter climb.
        \\
    );
}
