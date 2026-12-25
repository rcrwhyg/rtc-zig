//! AVI playback: decode -> bounded queue -> paced consumer (book ch03 / 3.4).
//!
//! `ch03/05_avi_decode` decodes frames. This lesson connects the decoder to a
//! render queue, which is what an actual player does: a producer thread
//! decodes ahead, a bounded queue absorbs the difference between decode and
//! display rates, and the consumer drops stale frames instead of growing
//! latency.
//!
//!   rtc-zig run ch03/06_avi_playback
//!   rtc-zig run ch03/06_avi_playback -- --count 250 --render-ms 40
//!   rtc-zig run ch03/06_avi_playback -- --decode-fps 0 --capacity 2 --policy oldest
//!
//! By default both sides run at the file's rate, so every decoded frame is
//! shown. `--render-ms` makes the consumer slower; `--decode-fps 0` removes
//! producer pacing. Either way the queue bound keeps latency flat and the
//! statistics show what was skipped.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const avi = @import("../../file/avi.zig");
const h264 = @import("../../codec/h264.zig");
const render = @import("../../video/render_queue.zig");
const ppm = @import("../../video/ppm.zig");
const time = @import("../../common/time.zig");
const Frame = @import("../../video/frame.zig").Frame;

const max_bytes: usize = 512 * 1024 * 1024;
const default_path = "testdata/rtcbook/ch03/04_AVIPlayer/example.avi";

const Producer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    queue: *render.RenderQueue,
    decoder: *h264.Decoder,
    data: []const u8,
    file: *const avi.File,
    start: usize,
    end: usize,
    width: u32,
    height: u32,
    decode_fps: u32,
    running: std.atomic.Value(bool) = .init(true),
    submitted: usize = 0,
    decoded: usize = 0,
    errors: usize = 0,

    fn run(self: *Producer) void {
        // Closing on every exit path unblocks the consumer's `pop`.
        defer self.queue.close(self.io);

        var pacer: ?render.Pacer = if (self.decode_fps > 0)
            render.Pacer.init(self.io, self.decode_fps)
        else
            null;

        var index = self.start;
        while (index < self.end and self.running.load(.acquire)) : (index += 1) {
            if (pacer) |*p| p.wait(self.io) catch break;
            if (!self.running.load(.acquire)) break;

            const payload = self.file.frameData(self.data, index) orelse break;
            self.submitted += 1;
            const maybe_frame = self.decoder.decode(self.gpa, payload, self.width, self.height) catch {
                self.errors += 1;
                break;
            };
            if (maybe_frame) |frame| self.publish(frame);
        }

        // Reordered streams still hold a few pictures.
        while (self.running.load(.acquire)) {
            const maybe_frame = self.decoder.flush(self.gpa, self.width, self.height) catch {
                self.errors += 1;
                break;
            };
            const frame = maybe_frame orelse break;
            self.publish(frame);
        }
    }

    fn publish(self: *Producer, frame: Frame) void {
        var owned = frame;
        // Measure from the moment the picture becomes visible to the queue.
        owned.pts = time.monotonic(self.io);
        self.decoded += 1;
        self.queue.push(self.io, owned) catch {};
    }
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const path = args.value(argv, "--file") orelse default_path;
    const start = try args.u32Value(argv, "--start", 0);
    const count = try args.u32Value(argv, "--count", 250);
    const render_ms = try args.u32Value(argv, "--render-ms", 0);
    const capacity = try args.u32Value(argv, "--capacity", 4);
    const save_at = try args.u32Value(argv, "--save-at", 1);
    const out_path = args.value(argv, "--out");
    const explicit_decode_fps = optionalU32(argv, "--decode-fps") catch {
        try ctx.stdout.writeAll("--decode-fps expects an integer\n");
        return;
    };
    const explicit_render_fps = optionalU32(argv, "--render-fps") catch {
        try ctx.stdout.writeAll("--render-fps expects an integer\n");
        return;
    };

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

    const data = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        path,
        ctx.gpa,
        .limited(max_bytes),
    ) catch |err| {
        try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };
    defer ctx.gpa.free(data);

    var file = avi.parse(ctx.gpa, data) catch |err| {
        try ctx.stdout.print("not a readable AVI: {s}\n", .{@errorName(err)});
        return;
    };
    defer file.deinit();

    const stream_index = file.video_stream orelse {
        try ctx.stdout.writeAll("no video stream in this file\n");
        return;
    };
    const stream = file.streams[stream_index];
    if (!std.mem.eql(u8, &stream.compression, "H264") and
        !std.mem.eql(u8, &stream.compression, "h264"))
    {
        try ctx.stdout.print("video is {s}, not H.264\n", .{&stream.compression});
        return;
    }
    if (stream.width == 0 or stream.height == 0) {
        try ctx.stdout.writeAll("the video stream has no usable dimensions\n");
        return;
    }

    const file_fps: u32 = blk: {
        const rounded = @round(file.fps());
        if (rounded < 1) break :blk 30;
        break :blk @intFromFloat(rounded);
    };
    const decode_fps = explicit_decode_fps orelse file_fps;
    const render_fps = explicit_render_fps orelse file_fps;
    if (render_fps == 0) {
        try ctx.stdout.writeAll("render fps must be greater than zero\n");
        return;
    }

    const end = @min(@as(usize, start) + @as(usize, count), file.frames.len);
    if (start >= end) {
        try ctx.stdout.print("nothing to play: start {d}, {d} frames\n", .{ start, file.frames.len });
        return;
    }

    var decoder = openDecoder(ctx, args.value(argv, "--dll")) catch |err| {
        try ctx.stdout.print("cannot start the H.264 decoder: {s}\n", .{@errorName(err)});
        if (err == error.OpenH264Unavailable) {
            try ctx.stdout.print("try --dll {s}\n", .{h264.vendored_dll});
            try ctx.stdout.print("loader: {s}\n", .{h264.Decoder.lastError()});
        }
        return;
    };
    defer decoder.deinit();

    var queue = try render.RenderQueue.init(ctx.gpa, capacity, policy);
    defer queue.deinit(ctx.io);

    var producer: Producer = .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .queue = &queue,
        .decoder = &decoder,
        .data = data,
        .file = &file,
        .start = start,
        .end = end,
        .width = stream.width,
        .height = stream.height,
        .decode_fps = decode_fps,
    };

    try ctx.stdout.print("file    : {s}\n", .{path});
    try ctx.stdout.print("video   : {d}x{d}, playing frames {d}..{d}\n", .{
        stream.width,
        stream.height,
        start,
        end,
    });
    try ctx.stdout.print("pipeline: decode {s} -> queue {d}/{s} -> render {d} fps\n", .{
        if (decode_fps == 0) "as fast as possible" else "paced",
        capacity,
        @tagName(policy),
        render_fps,
    });
    if (render_ms > 0) try ctx.stdout.print("work    : {d} ms per rendered frame\n", .{render_ms});
    try ctx.stdout.flush();

    var watch = time.Stopwatch.start(ctx.io);
    const producer_thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    var joined = false;
    defer {
        producer.running.store(false, .release);
        if (!joined) producer_thread.join();
    }

    var pacer = render.Pacer.init(ctx.io, render_fps);
    var rendered: usize = 0;
    var saved = false;
    var latency_min: i128 = std.math.maxInt(i128);
    var latency_max: i128 = 0;
    var latency_sum: i128 = 0;

    // Pace first, then take the next frame: the wait is part of display
    // latency, and a full queue is allowed to drop stale frames while we wait.
    // `pop` blocks while the producer is decoding and returns null after the
    // producer closes the queue and every buffered frame has been consumed.
    while (true) {
        try pacer.wait(ctx.io);
        const maybe_frame = queue.pop(ctx.io) orelse break;
        var frame = maybe_frame;
        defer frame.deinit();

        const latency_ns = time.elapsedSince(ctx.io, frame.pts).nanoseconds;
        if (latency_ns < latency_min) latency_min = latency_ns;
        if (latency_ns > latency_max) latency_max = latency_ns;
        latency_sum += latency_ns;

        rendered += 1;
        if (!saved and rendered >= save_at) {
            if (out_path) |out| {
                ppm.writeI420(ctx.io, ctx.gpa, out, &frame) catch |err| {
                    try ctx.stdout.print("could not save {s}: {s}\n", .{ out, @errorName(err) });
                };
            }
            saved = true;
        }

        try time.sleepMilliseconds(ctx.io, render_ms);
    }

    producer_thread.join();
    joined = true;

    const elapsed_ms = watch.elapsedMilliseconds(ctx.io);
    const stats = queue.stats();

    try ctx.stdout.print("\nsubmitted: {d} access units\n", .{producer.submitted});
    try ctx.stdout.print("decoded  : {d} pictures ({d} errors)\n", .{ producer.decoded, producer.errors });
    try ctx.stdout.print("accepted : {d}\n", .{stats.pushed});
    try ctx.stdout.print(
        "dropped  : {d} (oldest {d}, newest {d})\n",
        .{ stats.dropped_oldest + stats.dropped_newest, stats.dropped_oldest, stats.dropped_newest },
    );
    try ctx.stdout.print("rendered : {d}\n", .{rendered});
    try ctx.stdout.print("high     : {d} frames in the queue\n", .{stats.high_water});
    try ctx.stdout.print("elapsed  : {d} ms\n", .{elapsed_ms});
    if (elapsed_ms > 0 and rendered > 0) {
        const tenths: u64 = @intCast(@as(u128, rendered) * 10_000 / @as(u64, @intCast(elapsed_ms)));
        try ctx.stdout.print("rate     : {d}.{d:0>1} rendered frames/s\n", .{ tenths / 10, tenths % 10 });
    }

    if (rendered > 0) {
        const count_i: i128 = @intCast(rendered);
        const average = @divTrunc(latency_sum, count_i);
        const min_ms = @divTrunc(latency_min, std.time.ns_per_ms);
        const avg_ms = @divTrunc(average, std.time.ns_per_ms);
        const max_ms = @divTrunc(latency_max, std.time.ns_per_ms);
        const min_frac: u32 = @intCast(@divTrunc(@mod(latency_min, std.time.ns_per_ms), 100_000));
        const avg_frac: u32 = @intCast(@divTrunc(@mod(average, std.time.ns_per_ms), 100_000));
        const max_frac: u32 = @intCast(@divTrunc(@mod(latency_max, std.time.ns_per_ms), 100_000));
        try ctx.stdout.print(
            "latency  : min {d}.{d:0>1} ms, avg {d}.{d:0>1} ms, max {d}.{d:0>1} ms\n",
            .{ min_ms, min_frac, avg_ms, avg_frac, max_ms, max_frac },
        );
    }

    if (out_path) |out| {
        if (saved) {
            try ctx.stdout.print("saved    : {s} (rendered frame {d})\n", .{ out, save_at });
        } else {
            try ctx.stdout.writeAll("saved    : nothing was rendered\n");
        }
    }
}

fn optionalU32(argv: []const []const u8, name: []const u8) !?u32 {
    const text = args.value(argv, name) orelse return null;
    return std.fmt.parseInt(u32, text, 10) catch {
        return error.InvalidArgument;
    };
}

fn openDecoder(ctx: Context, explicit_path: ?[]const u8) !h264.Decoder {
    if (explicit_path) |path| {
        return h264.Decoder.init(ctx.gpa, path);
    }

    const candidates = [_][]const u8{ h264.bare_dll, h264.vendored_dll };
    for (candidates) |candidate| {
        const decoder = h264.Decoder.init(ctx.gpa, candidate) catch |err| {
            if (err == error.OpenH264Unavailable) continue;
            return err;
        };
        return decoder;
    }
    return error.OpenH264Unavailable;
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Play the AVI sample through a bounded render queue.
        \\
        \\Usage:
        \\  rtc-zig run ch03/06_avi_playback [options]
        \\
        \\Options:
        \\  --file <path>       AVI to play (default: testdata/rtcbook/ch03/04_AVIPlayer/example.avi)
        \\  --start <n>         First frame (default 0; use a key frame)
        \\  --count <n>         How many frames (default 250)
        \\  --decode-fps <n>    Producer pacing; 0 means as fast as possible (default: file rate)
        \\  --render-fps <n>    Consumer rate (default: file rate)
        \\  --render-ms <n>     Simulated work per rendered frame (default 0)
        \\  --capacity <n>      Queue bound (default 4)
        \\  --policy <p>        oldest or newest (default oldest)
        \\  --out <path>        Save one rendered frame as PPM
        \\  --save-at <n>       Which rendered frame to save (default 1)
        \\  --dll <path>        OpenH264 DLL
        \\
    );
}
