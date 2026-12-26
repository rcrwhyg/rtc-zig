//! A/V sync: the audio device clock drives a decoded video queue.
//!
//! Provenance: toc-topic (5.1.3 audio/video synchronization) +
//! project-original scheduler and Windows render backend.
//!
//! The lesson plays a generated tone on the render device and the H.264 video
//! from the AVI sample at the same time. The tone is the master clock: each
//! decoded frame carries its container timestamp, and the consumer waits until
//! the audio playhead reaches it. Frames that are already more than
//! `--late-drop-ms` behind are skipped instead of shown, which is what stops
//! latency from growing when the display cannot keep up.
//!
//! `--passes` replays the selected range, so a two-minute run does not need a
//! two-minute file. Without a render device (or with `--no-audio`) the lesson
//! falls back to the monotonic clock and reports video-only timing.
//!
//!   rtc-zig run ch05/01_av_sync
//!   rtc-zig run ch05/01_av_sync -- --count 901 --passes 4
//!   rtc-zig run ch05/01_av_sync -- --no-audio --count 250
//!   rtc-zig run ch05/01_av_sync -- --late-drop-ms 50 --tolerance-ms 10

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const avi = @import("../../file/avi.zig");
const h264 = @import("../../codec/h264.zig");
const render = @import("../../video/render_queue.zig");
const ppm = @import("../../video/ppm.zig");
const time = @import("../../common/time.zig");
const audio_device = @import("../../audio/device.zig");
const audio_render = @import("../../audio/render.zig");
const tone_mod = @import("../../audio/tone.zig");
const av = @import("../../av/sync.zig");
const Frame = @import("../../video/frame.zig").Frame;

const max_bytes: usize = 512 * 1024 * 1024;
const default_path = "testdata/rtcbook/ch03/04_AVIPlayer/example.avi";

const Audio = struct {
    player: audio_render.Render,
    clock: av.AudioClock,
    info: audio_render.Info,
};

const OpenedDecoder = struct {
    decoder: h264.Decoder,
    /// Path that actually loaded, so a replay pass can reopen it.
    path: []const u8,
};

const Producer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    queue: *render.RenderQueue,
    decoder: h264.Decoder,
    dll_path: []const u8,
    data: []const u8,
    file: *const avi.File,
    /// First input index on pass 0. The caller already decoded the frame
    /// before it, so the producer starts after it.
    begin: usize,
    /// First input index on later passes.
    start: usize,
    end: usize,
    width: u32,
    height: u32,
    frame_duration: av.Duration,
    passes: u32,
    running: std.atomic.Value(bool) = .init(true),
    done: std.atomic.Value(bool) = .init(false),
    submitted: usize = 0,
    decoded: usize = 0,
    errors: usize = 0,
    media_index: usize = 0,
    /// False between `deinit` and a successful reopen of the decoder.
    decoder_live: bool = true,

    fn run(self: *Producer) void {
        // Closing every exit path unblocks the consumer's `tryPop`; `done`
        // then tells it that no more frames can arrive.
        defer {
            if (self.decoder_live) self.decoder.deinit();
            self.queue.close(self.io);
            self.done.store(true, .release);
        }

        var pass: u32 = 0;
        while (pass < self.passes and self.running.load(.acquire)) : (pass += 1) {
            if (pass > 0) {
                // Every pass starts at an IDR again. Reopening the decoder is
                // the simplest way to guarantee that no state leaks across the
                // loop boundary.
                self.decoder_live = false;
                self.decoder.deinit();
                self.decoder = h264.Decoder.init(self.gpa, self.io, self.dll_path) catch {
                    self.errors += 1;
                    self.running.store(false, .release);
                    break;
                };
                self.decoder_live = true;
            }

            var index = if (pass == 0) self.begin else self.start;
            while (index < self.end and self.running.load(.acquire)) : (index += 1) {
                const payload = self.file.frameData(self.data, index) orelse break;
                self.submitted += 1;
                const maybe_frame = self.decoder.decode(self.gpa, payload, self.width, self.height) catch {
                    self.errors += 1;
                    self.running.store(false, .release);
                    break;
                };
                if (maybe_frame) |frame| self.publish(frame);
            }

            // Reordered streams still hold a few pictures at the end of a pass.
            while (self.running.load(.acquire)) {
                const maybe_frame = self.decoder.flush(self.gpa, self.width, self.height) catch {
                    self.errors += 1;
                    self.running.store(false, .release);
                    break;
                };
                const frame = maybe_frame orelse break;
                self.publish(frame);
            }
        }
    }

    fn publish(self: *Producer, frame: Frame) void {
        var owned = frame;
        // The media timeline starts at zero for this playback, not at the
        // AVI's absolute container time.
        owned.pts = av.mediaTimestamp(self.media_index, self.frame_duration);
        self.media_index += 1;
        self.decoded += 1;
        // The queue, not a wall-clock pacer, limits how far ahead the decoder
        // runs. Blocking here is what keeps frames in order on a slow start.
        self.queue.pushBlocking(self.io, owned) catch {
            self.running.store(false, .release);
        };
    }
};

const Preroll = struct {
    frame: Frame,
    next_index: usize,
    submitted: usize,
};

/// Decodes access units until the decoder emits its first picture. The frame
/// is what the renderer shows at media time zero; `next_index` is where the
/// producer thread continues.
fn preRoll(
    gpa: std.mem.Allocator,
    decoder: *h264.Decoder,
    data: []const u8,
    file: *const avi.File,
    start: usize,
    end: usize,
    width: u32,
    height: u32,
) !Preroll {
    var index = start;
    var submitted: usize = 0;
    while (index < end) : (index += 1) {
        const payload = file.frameData(data, index) orelse return error.TruncatedFrame;
        submitted += 1;
        const maybe_frame = try decoder.decode(gpa, payload, width, height);
        if (maybe_frame) |frame| {
            return .{ .frame = frame, .next_index = index + 1, .submitted = submitted };
        }
    }
    // A one-frame range can end before the decoder has emitted the picture
    // (the first access unit may carry parameter sets only). Drain it so the
    // caller still gets something to show.
    if (try decoder.flush(gpa, width, height)) |frame| {
        return .{ .frame = frame, .next_index = end, .submitted = submitted };
    }
    return error.NoDecodedFrame;
}

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const path = args.value(argv, "--file") orelse default_path;
    const start = try args.u32Value(argv, "--start", 0);
    const count = try args.u32Value(argv, "--count", 250);
    const passes = try args.u32Value(argv, "--passes", 1);
    const capacity = try args.u32Value(argv, "--capacity", 8);
    const frequency = try args.u32Value(argv, "--freq", 440);
    const block_ms = try args.u32Value(argv, "--block-ms", 10);
    const poll_ms = try args.u32Value(argv, "--poll-ms", 5);
    const print_every_ms = try args.u32Value(argv, "--print-every-ms", 1000);
    const late_drop_ms = try args.u32Value(argv, "--late-drop-ms", 100);
    const tolerance_ms = try args.u32Value(argv, "--tolerance-ms", 5);
    const save_at = try args.u32Value(argv, "--save-at", 1);
    const out_path = args.value(argv, "--out");
    const no_audio = args.flag(argv, "--no-audio");

    const amplitude = blk: {
        const text = args.value(argv, "--amplitude") orelse break :blk 0.15;
        break :blk std.fmt.parseFloat(f64, text) catch {
            try ctx.stdout.print("--amplitude expects a number, got '{s}'\n", .{text});
            return;
        };
    };

    if (count == 0 or passes == 0) {
        try ctx.stdout.writeAll("--count and --passes must be greater than zero\n");
        return;
    }
    if (capacity == 0) {
        try ctx.stdout.writeAll("queue capacity must be greater than zero\n");
        return;
    }
    if (poll_ms == 0) {
        try ctx.stdout.writeAll("--poll-ms must be greater than zero\n");
        return;
    }
    if (amplitude < 0.0 or amplitude > 1.0) {
        try ctx.stdout.writeAll("--amplitude must be in 0..1\n");
        return;
    }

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

    const frame_duration = frameDuration(file) orelse {
        try ctx.stdout.writeAll("the file does not declare a video frame rate\n");
        return;
    };

    const end = @min(@as(usize, start) + @as(usize, count), file.frames.len);
    if (start >= end) {
        try ctx.stdout.print("nothing to play: start {d}, {d} frames\n", .{ start, file.frames.len });
        return;
    }
    if (passes > 1 and !file.frames[start].keyframe) {
        try ctx.stdout.print(
            "frame {d} is not a key frame; --passes needs a key frame to restart from\n",
            .{start},
        );
        return;
    }

    var opened = openDecoder(ctx, args.value(argv, "--dll")) catch |err| {
        try ctx.stdout.print("cannot start the H.264 decoder: {s}\n", .{@errorName(err)});
        if (err == error.OpenH264Unavailable or err == error.OpenH264HashMismatch) {
            try ctx.stdout.print("try --dll {s}\n", .{h264.vendored_dll});
            try ctx.stdout.print("trusted SHA-256: {s}\n", .{h264.trusted_sha256});
            try ctx.stdout.print("loader: {s}\n", .{h264.Decoder.lastError()});
        }
        return;
    };
    var decoder_moved = false;
    defer if (!decoder_moved) opened.decoder.deinit();

    var queue = try render.RenderQueue.init(ctx.gpa, capacity, .oldest);
    defer queue.deinit(ctx.io);

    var audio: ?Audio = null;
    defer if (audio) |*a| a.player.deinit();

    if (!no_audio) {
        audio = tryOpenAudio(ctx, argv, block_ms) catch |err| blk: {
            try ctx.stdout.print(
                "audio   : {s} ({s}); falling back to the monotonic clock\n",
                .{ @errorName(err), audio_render.lastError() },
            );
            break :blk null;
        };
    }

    var tone = tone_mod.StreamTone.init(
        if (audio) |a| a.info.format.sample_rate else 48_000,
        if (audio) |a| a.info.format.channels else 2,
        @floatFromInt(frequency),
        amplitude,
    );

    const scheduler = av.Scheduler.init(
        .fromMilliseconds(@intCast(tolerance_ms)),
        .fromMilliseconds(@intCast(late_drop_ms)),
    );

    try ctx.stdout.print("file    : {s}\n", .{path});
    try ctx.stdout.print("video   : {d}x{d}, frames {d}..{d}, {d} pass(es), {d:.3} ms/frame\n", .{
        stream.width,
        stream.height,
        start,
        end,
        passes,
        @as(f64, @floatFromInt(frame_duration.nanoseconds)) / 1_000_000.0,
    });
    try ctx.stdout.print("pipeline: decode on demand -> queue {d} (blocking) -> present on the master clock\n", .{
        capacity,
    });
    try ctx.stdout.flush();

    // Decode the first frame synchronously. This absorbs the OpenH264 startup
    // cost before the clock starts, so it is not charged to A/V sync.
    const preroll = preRoll(
        ctx.gpa,
        &opened.decoder,
        data,
        &file,
        start,
        end,
        stream.width,
        stream.height,
    ) catch |err| {
        try ctx.stdout.print("cannot decode the first frame: {s}\n", .{@errorName(err)});
        return;
    };
    var first = preroll.frame;
    first.pts = av.mediaTimestamp(0, frame_duration);
    var pending: ?Frame = first;
    var pending_waited = false;

    var producer: Producer = .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .queue = &queue,
        .decoder = opened.decoder,
        .dll_path = opened.path,
        .data = data,
        .file = &file,
        .begin = preroll.next_index,
        .start = start,
        .end = end,
        .width = stream.width,
        .height = stream.height,
        .frame_duration = frame_duration,
        .passes = passes,
        .submitted = preroll.submitted,
        .decoded = 1,
        .media_index = 1,
    };

    const producer_thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    var joined = false;
    defer {
        producer.running.store(false, .release);
        if (!joined) {
            // A producer blocked on a full queue would otherwise wait forever
            // once the consumer has stopped.
            queue.close(ctx.io);
            producer_thread.join();
        }
    }
    // The producer owns the decoder from here on; the outer `defer` must not
    // close it twice.
    decoder_moved = true;

    if (audio) |*a| {
        a.player.start(renderTone, &tone) catch |err| {
            try ctx.stdout.print(
                "audio   : start failed ({s}); falling back to the monotonic clock\n",
                .{@errorName(err)},
            );
            a.player.deinit();
            audio = null;
        };
    }
    if (audio == null) {
        try ctx.stdout.writeAll("clock   : monotonic (video only)\n");
    } else {
        try ctx.stdout.print("clock   : audio playhead ({d} Hz, buffer {d} frames)\n", .{
            audio.?.info.format.sample_rate,
            audio.?.info.buffer_frames,
        });
    }
    try ctx.stdout.flush();

    // Start the master clock only after the decoder thread is ready. In the
    // fallback path this keeps thread-start latency out of the video timeline.
    const origin = time.monotonic(ctx.io);
    var watch = time.Stopwatch{ .started = origin };

    var presented: usize = 0;
    var dropped_late: usize = 0;
    var waits: usize = 0;
    var wait_max_ns: i96 = 0;
    var saved = false;

    var sync_min_ns: i96 = std.math.maxInt(i96);
    var sync_max_ns: i96 = std.math.minInt(i96);
    var sync_sum_ns: i128 = 0;
    var last_video_ns: i96 = 0;
    var last_error_ns: i96 = 0;

    var drift_set = false;
    var drift_origin_audio_ns: i96 = 0;
    var drift_origin_wall_ns: i96 = 0;
    var drift_last_ns: i96 = 0;
    var drift_min_ns: i96 = std.math.maxInt(i96);
    var drift_max_ns: i96 = std.math.minInt(i96);

    var last_report_ms: i64 = 0;

    while (true) {
        if (pending == null) {
            pending = queue.tryPop(ctx.io);
            if (pending == null) {
                if (producer.done.load(.acquire)) break;
                try time.sleepMilliseconds(ctx.io, @intCast(poll_ms));
                continue;
            }
            pending_waited = false;
        }

        const frame_pts = pending.?.pts;
        const master = masterNow(ctx.io, if (audio) |*a| a else null, origin);

        switch (scheduler.decide(frame_pts, master)) {
            .wait => {
                if (!pending_waited) {
                    waits += 1;
                    pending_waited = true;
                }
                const remaining = scheduler.waitRemaining(frame_pts, master).nanoseconds;
                wait_max_ns = @max(wait_max_ns, remaining);
                // Cap the sleep so the loop can still report and notice a
                // finished producer promptly.
                const cap: i96 = @as(i96, @intCast(poll_ms)) * std.time.ns_per_ms;
                const sleep_ns = @min(remaining, cap);
                if (sleep_ns > 0) {
                    try ctx.io.sleep(av.Duration.fromNanoseconds(sleep_ns), .awake);
                }
            },
            .drop => {
                dropped_late += 1;
                pending.?.deinit();
                pending = null;
            },
            .present => {
                const shown_at = masterNow(ctx.io, if (audio) |*a| a else null, origin);
                const error_ns = shown_at.nanoseconds - frame_pts.nanoseconds;
                sync_min_ns = @min(sync_min_ns, error_ns);
                sync_max_ns = @max(sync_max_ns, error_ns);
                sync_sum_ns += error_ns;
                last_video_ns = frame_pts.nanoseconds;
                last_error_ns = error_ns;

                var frame = pending.?;
                pending = null;
                defer frame.deinit();

                presented += 1;
                if (!saved and presented >= save_at) {
                    if (out_path) |out| {
                        ppm.writeI420(ctx.io, ctx.gpa, out, &frame) catch |err| {
                            try ctx.stdout.print("could not save {s}: {s}\n", .{ out, @errorName(err) });
                        };
                    }
                    saved = true;
                }
            },
        }

        const elapsed_ms = watch.elapsedMilliseconds(ctx.io);
        if (elapsed_ms - last_report_ms >= @as(i64, @intCast(print_every_ms))) {
            last_report_ms = elapsed_ms;
            var drift_now: ?i96 = null;
            if (audio) |*a| {
                const audio_ns = a.clock.position(a.player.frames()).nanoseconds;
                const wall_ns = watch.elapsed(ctx.io).nanoseconds;
                if (!drift_set) {
                    drift_origin_audio_ns = audio_ns;
                    drift_origin_wall_ns = wall_ns;
                    drift_set = true;
                }
                drift_last_ns = (audio_ns - drift_origin_audio_ns) -
                    (wall_ns - drift_origin_wall_ns);
                drift_min_ns = @min(drift_min_ns, drift_last_ns);
                drift_max_ns = @max(drift_max_ns, drift_last_ns);
                drift_now = drift_last_ns;
            }
            try reportProgress(
                ctx,
                elapsed_ms,
                last_video_ns,
                last_error_ns,
                presented,
                dropped_late,
                waits,
                @min(queue.inFlight(), @as(usize, capacity)),
                drift_now,
            );
        }
    }

    producer_thread.join();
    joined = true;

    // Stop the tone before reading the final counters. The outer `defer` will
    // call `deinit`, and a second `stop` is a no-op.
    if (audio) |*a| {
        a.player.stop();
        if (a.player.frames() > 0) {
            try ctx.stdout.print("audio   : {d} frames, {d} blocks, {d} glitches\n", .{
                a.player.frames(),
                a.player.blocks(),
                a.player.glitches(),
            });
        }
    }

    const elapsed_ms = watch.elapsedMilliseconds(ctx.io);
    const stats = queue.stats();
    const media_ms: i96 = @divTrunc(
        @as(i96, @intCast(last_video_ns)) + frame_duration.nanoseconds,
        std.time.ns_per_ms,
    );

    try ctx.stdout.print("\nsubmitted: {d} access units in {d} pass(es)\n", .{ producer.submitted, passes });
    try ctx.stdout.print("decoded  : {d} pictures ({d} errors)\n", .{ producer.decoded, producer.errors });
    try ctx.stdout.print("present  : {d}\n", .{presented});
    try ctx.stdout.print(
        "late     : {d} scheduler drops, {d} queue drops (oldest {d}, newest {d})\n",
        .{
            dropped_late,
            stats.dropped_oldest + stats.dropped_newest,
            stats.dropped_oldest,
            stats.dropped_newest,
        },
    );
    try ctx.stdout.print("waits    : {d} (longest {d:.1} ms)\n", .{
        waits,
        @as(f64, @floatFromInt(wait_max_ns)) / 1_000_000.0,
    });
    if (presented > 0) {
        const average_ns: i96 = @intCast(@divTrunc(sync_sum_ns, @as(i128, @intCast(presented))));
        try ctx.stdout.print("sync err : min {d:.1} ms, avg {d:.1} ms, max {d:.1} ms\n", .{
            @as(f64, @floatFromInt(sync_min_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(average_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(sync_max_ns)) / 1_000_000.0,
        });
    } else {
        try ctx.stdout.writeAll("sync err : nothing was presented\n");
    }
    if (drift_set) {
        try ctx.stdout.print("av drift : last {d:.1} ms, min {d:.1} ms, max {d:.1} ms\n", .{
            @as(f64, @floatFromInt(drift_last_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(drift_min_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(drift_max_ns)) / 1_000_000.0,
        });
    }
    try ctx.stdout.print("elapsed  : {d} ms for about {d} ms of media\n", .{ elapsed_ms, media_ms });
    if (producer.errors > 0) {
        try ctx.stdout.writeAll("note     : decode errors stopped the producer early\n");
    }
    if (out_path) |out| {
        if (saved) {
            try ctx.stdout.print("saved    : {s} (presented frame {d})\n", .{ out, save_at });
        } else {
            try ctx.stdout.writeAll("saved    : nothing was presented\n");
        }
    }
}

fn renderTone(samples: []f32, info: audio_render.Info, user: ?*anyopaque) void {
    _ = info;
    const source: *tone_mod.StreamTone = @ptrCast(@alignCast(user.?));
    source.fillF32(samples);
}

/// Current master position on the playback timeline.
fn masterNow(io: std.Io, audio: ?*Audio, origin: std.Io.Clock.Timestamp) std.Io.Timestamp {
    if (audio) |a| return a.clock.position(a.player.frames());
    const elapsed = origin.durationTo(time.monotonic(io)).raw;
    return std.Io.Timestamp.fromNanoseconds(elapsed.nanoseconds);
}

fn frameDuration(file: avi.File) ?av.Duration {
    if (file.micro_sec_per_frame > 0) {
        return .fromNanoseconds(@as(i96, file.micro_sec_per_frame) * std.time.ns_per_us);
    }
    const fps = file.fps();
    if (fps <= 0.0) return null;
    return .fromNanoseconds(@intFromFloat(@round(@as(f64, std.time.ns_per_s) / fps)));
}

fn tryOpenAudio(ctx: Context, argv: []const []const u8, block_ms: u32) !Audio {
    const devices = try audio_device.enumerate(ctx.gpa, .render);
    defer audio_device.freeDevices(ctx.gpa, devices);
    if (devices.len == 0) return error.NoRenderDevice;

    var selected: ?audio_device.DeviceInfo = null;
    defer if (selected) |*info| info.deinit(ctx.gpa);

    if (args.value(argv, "--device")) |text| {
        const index = std.fmt.parseInt(usize, text, 10) catch return error.InvalidDeviceIndex;
        if (index >= devices.len) return error.DeviceIndexOutOfRange;
        selected = .{
            .id = try ctx.gpa.dupe(u8, devices[index].id),
            .name = try ctx.gpa.dupe(u8, devices[index].name),
        };
    } else {
        selected = try audio_device.defaultDevice(ctx.gpa, .render);
    }

    const target = selected orelse return error.NoDefaultRenderDevice;
    var player = try audio_render.Render.open(ctx.gpa, target.id, .{ .block_ms = block_ms });
    errdefer player.deinit();

    const info = player.info();
    try ctx.stdout.print(
        "device  : {s} (f32, {d} Hz, {d} ch, buffer {d} frames)\n",
        .{
            target.name,
            info.format.sample_rate,
            info.format.channels,
            info.buffer_frames,
        },
    );

    return .{
        .player = player,
        .clock = av.AudioClock.init(info.format.sample_rate, info.buffer_frames),
        .info = info,
    };
}

fn reportProgress(
    ctx: Context,
    elapsed_ms: i64,
    video_ns: i96,
    error_ns: i96,
    presented: usize,
    dropped: usize,
    waits: usize,
    queued: usize,
    drift_ns: ?i96,
) !void {
    try ctx.stdout.print(
        "t={d:>6.1}s video={d:>7.3}s err={d:>8.1}ms present={d} drop={d} wait={d} q={d}",
        .{
            @as(f64, @floatFromInt(elapsed_ms)) / 1000.0,
            @as(f64, @floatFromInt(video_ns)) / 1e9,
            @as(f64, @floatFromInt(error_ns)) / 1e6,
            presented,
            dropped,
            waits,
            queued,
        },
    );
    if (drift_ns) |drift| {
        try ctx.stdout.print(" drift={d:>7.1}ms", .{
            @as(f64, @floatFromInt(drift)) / 1e6,
        });
    }
    try ctx.stdout.writeByte('\n');
}

fn openDecoder(ctx: Context, explicit_path: ?[]const u8) !OpenedDecoder {
    if (explicit_path) |path| {
        return .{ .decoder = try h264.Decoder.init(ctx.gpa, ctx.io, path), .path = path };
    }
    const decoder = try h264.Decoder.init(ctx.gpa, ctx.io, h264.vendored_dll);
    return .{ .decoder = decoder, .path = h264.vendored_dll };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Play the AVI sample with the audio device as the master clock.
        \\
        \\Usage:
        \\  rtc-zig run ch05/01_av_sync [options]
        \\
        \\Options:
        \\  --file <path>        AVI to play (default: testdata/rtcbook/ch03/04_AVIPlayer/example.avi)
        \\  --start <n>          First frame; a key frame when --passes > 1 (default 0)
        \\  --count <n>          Frames per pass (default 250)
        \\  --passes <n>         Repeat the range to reach a longer run (default 1)
        \\  --capacity <n>       Queue bound (default 8)
        \\  --late-drop-ms <n>   Drop a frame this far behind the audio clock (default 100)
        \\  --tolerance-ms <n>   Present a frame this much early (default 5)
        \\  --poll-ms <n>        Longest sleep while waiting for a frame (default 5)
        \\  --print-every-ms <n> Progress interval (default 1000)
        \\  --no-audio           Use the monotonic clock; video only
        \\  --device <index>     Render device index (default: system default)
        \\  --block-ms <n>       Requested audio buffer duration (default 10)
        \\  --freq <hz>          Tone frequency (default 440)
        \\  --amplitude <0..1>   Tone amplitude (default 0.15)
        \\  --out <path>         Save one presented frame as PPM
        \\  --save-at <n>        Which presented frame to save (default 1)
        \\  --dll <path>         Verified OpenH264 2.0.0 x64 DLL
        \\
    );
}
