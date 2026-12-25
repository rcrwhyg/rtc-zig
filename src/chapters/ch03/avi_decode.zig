//! Decode the AVI sample with OpenH264 (book ch03 / 3.4 follow-up).
//!
//! `ch03/04_avi_player` stops at the container and the Annex-B boundaries.
//! This lesson takes the next step: hand each access unit to the vendored
//! OpenH264 DLL and produce I420 frames. It is a Zig-side extension — the
//! upstream sample uses OpenCV's `VideoCapture` and never calls the codec
//! directly.
//!
//!   rtc-zig run ch03/05_avi_decode
//!   rtc-zig run ch03/05_avi_decode -- --count 250 --ppm first.ppm
//!   rtc-zig run ch03/05_avi_decode -- --dll third_party/openh264/win64/openh264-4.dll
//!
//! The DLL is loaded at run time; if it is missing, the lesson explains how to
//! point at it and exits without affecting the other lessons.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const avi = @import("../../file/avi.zig");
const h264 = @import("../../codec/h264.zig");
const ppm = @import("../../video/ppm.zig");
const time = @import("../../common/time.zig");
const Frame = @import("../../video/frame.zig").Frame;

const max_bytes: usize = 512 * 1024 * 1024;
const default_path = "testdata/rtcbook/ch03/04_AVIPlayer/example.avi";

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const path = args.value(argv, "--file") orelse default_path;
    const start = try args.u32Value(argv, "--start", 0);
    const count = try args.u32Value(argv, "--count", 1);
    const ppm_path = args.value(argv, "--ppm");
    const raw_path = args.value(argv, "--raw");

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
        try ctx.stdout.print("video is {s}, not H.264; no NAL units to decode\n", .{&stream.compression});
        return;
    }
    if (stream.width == 0 or stream.height == 0) {
        try ctx.stdout.writeAll("the video stream has no usable dimensions\n");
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

    try ctx.stdout.print("file    : {s}\n", .{path});
    try ctx.stdout.print("video   : {d}x{d}, {d} frames\n", .{ stream.width, stream.height, file.frames.len });
    try ctx.stdout.print("decoder : OpenH264, frames {d}..{d}\n\n", .{
        start,
        @min(@as(usize, start) + count, file.frames.len),
    });
    try ctx.stdout.flush();

    var watch = time.Stopwatch.start(ctx.io);
    var decoded: usize = 0;
    var buffered: usize = 0;
    var flushed: usize = 0;
    var errors: usize = 0;
    var saved = false;

    const end = @min(@as(usize, start) + @as(usize, count), file.frames.len);
    var index: usize = start;
    while (index < end) : (index += 1) {
        const payload = file.frameData(data, index) orelse break;

        const maybe_frame = decoder.decode(ctx.gpa, payload, stream.width, stream.height) catch |err| {
            try ctx.stdout.print("frame {d:<4}: decode failed: {s} ({s})\n", .{
                index,
                @errorName(err),
                h264.Decoder.lastError(),
            });
            errors += 1;
            // Later frames predict from this one; continuing would only add
            // noise, so stop at the first failure.
            break;
        };

        if (maybe_frame) |decoded_frame| {
            var frame = decoded_frame;
            defer frame.deinit();
            decoded += 1;
            try printFrame(ctx.stdout, index, payload.len, &frame);
            try saveIfNeeded(ctx, ppm_path, raw_path, &saved, &frame);
        } else {
            // Normal with reordered streams: the picture comes out on a later
            // call or when the decoder is flushed.
            buffered += 1;
        }
    }

    // Drain pictures the decoder may still hold.
    while (true) {
        const maybe_frame = decoder.flush(ctx.gpa, stream.width, stream.height) catch |err| {
            try ctx.stdout.print("flush failed: {s} ({s})\n", .{ @errorName(err), h264.Decoder.lastError() });
            break;
        };
        const decoded_frame = maybe_frame orelse break;
        var frame = decoded_frame;
        defer frame.deinit();
        decoded += 1;
        flushed += 1;
        try printFrame(ctx.stdout, null, 0, &frame);
        try saveIfNeeded(ctx, ppm_path, raw_path, &saved, &frame);
    }

    const elapsed_ms = watch.elapsedMilliseconds(ctx.io);
    try ctx.stdout.print(
        "\ndecoded : {d} frames ({d} buffered inputs, {d} drained at flush, {d} errors)\n",
        .{ decoded, buffered, flushed, errors },
    );
    try ctx.stdout.print("elapsed : {d} ms\n", .{elapsed_ms});
    if (elapsed_ms > 0 and decoded > 0) {
        const tenths: u64 = @intCast(@as(u128, decoded) * 10_000 / @as(u64, @intCast(elapsed_ms)));
        try ctx.stdout.print("rate    : {d}.{d:0>1} frames/s\n", .{ tenths / 10, tenths % 10 });
    }
    if (saved) {
        if (ppm_path) |out| try ctx.stdout.print("saved   : {s}\n", .{out});
        if (raw_path) |out| try ctx.stdout.print("saved   : {s} (raw i420)\n", .{out});
    }
    if (decoded == 0 and errors == 0) {
        try ctx.stdout.writeAll(
            "no picture was produced. If --start is not 0, start at a key frame (0, 250, ...).\n",
        );
    }
    if (errors > 0 and start != 0) {
        try ctx.stdout.writeAll(
            "P frames need the preceding SPS/PPS and IDR; use --start 0 or a key frame.\n",
        );
    }
}

fn saveIfNeeded(
    ctx: Context,
    ppm_path: ?[]const u8,
    raw_path: ?[]const u8,
    saved: *bool,
    frame: *const Frame,
) !void {
    if (saved.*) return;
    if (ppm_path) |out| {
        ppm.writeI420(ctx.io, ctx.gpa, out, frame) catch |err| {
            try ctx.stdout.print("  could not save {s}: {s}\n", .{ out, @errorName(err) });
        };
    }
    if (raw_path) |out| {
        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out, .data = frame.bytes() }) catch |err| {
            try ctx.stdout.print("  could not save {s}: {s}\n", .{ out, @errorName(err) });
        };
    }
    saved.* = true;
}

fn openDecoder(ctx: Context, explicit_path: ?[]const u8) !h264.Decoder {
    if (explicit_path) |path| {
        return h264.Decoder.init(ctx.gpa, path);
    }

    const candidates = [_][]const u8{ h264.bare_dll, h264.vendored_dll };
    var last_error: anyerror = error.OpenH264Unavailable;
    for (candidates) |candidate| {
        const decoder = h264.Decoder.init(ctx.gpa, candidate) catch |err| {
            if (err == error.OpenH264Unavailable) {
                last_error = err;
                continue;
            }
            return err;
        };
        return decoder;
    }
    return last_error;
}

fn printFrame(writer: *std.Io.Writer, index: ?usize, input_bytes: usize, frame: *const Frame) !void {
    const planes = frame.planes() catch {
        if (index) |number| {
            try writer.print("frame {d:<4}: {d} bytes -> {d}x{d}\n", .{
                number,
                input_bytes,
                frame.width,
                frame.height,
            });
        }
        return;
    };

    var sum_y: u64 = 0;
    for (planes.y.data) |value| sum_y += value;
    var sum_u: u64 = 0;
    for (planes.u.data) |value| sum_u += value;
    var sum_v: u64 = 0;
    for (planes.v.data) |value| sum_v += value;

    if (index) |number| {
        try writer.print(
            "frame {d:<4}: {d} bytes -> {d}x{d}, Y sum {d}, U sum {d}, V sum {d}\n",
            .{ number, input_bytes, frame.width, frame.height, sum_y, sum_u, sum_v },
        );
    } else {
        try writer.print(
            "flush     : -> {d}x{d}, Y sum {d}, U sum {d}, V sum {d}\n",
            .{ frame.width, frame.height, sum_y, sum_u, sum_v },
        );
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Decode the AVI sample's H.264 access units into I420 frames.
        \\
        \\Usage:
        \\  rtc-zig run ch03/05_avi_decode [options]
        \\
        \\Options:
        \\  --file <path>    AVI to read (default: testdata/rtcbook/ch03/04_AVIPlayer/example.avi)
        \\  --start <n>      First frame (default 0; use a key frame such as 250)
        \\  --count <n>      How many frames (default 1)
        \\  --ppm <path>     Save the first decoded frame as PPM
        \\  --raw <path>     Save the first decoded frame as raw I420
        \\  --dll <path>     OpenH264 DLL (default: next to the exe, then third_party/win64)
        \\
        \\The DLL is loaded at run time, so the rest of the CLI still works
        \\without it. The upstream 32-bit DLL cannot be loaded by this x64 binary.
        \\
    );
}
