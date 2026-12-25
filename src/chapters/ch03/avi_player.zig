//! AVI player lesson (TOC ch03 / 3.4.2; upstream `ch03/04_AVIPlayer`).
//!
//! The upstream sample is a dozen lines of OpenCV: it hands the file to
//! `cv2.VideoCapture` and draws frames. Nothing about the container is visible,
//! so there is no C++ logic to port — only the format to read.
//!
//! This lesson walks the RIFF/AVI structure, reports what is inside, and shows
//! the video frames the way the container stores them: H.264 access units with
//! Annex-B start codes. Decoding them needs a codec, covered by the ch6 lessons; what
//! is verified here is the container and the frame boundaries.
//!
//! Run:
//!   rtc-zig run ch03/04_avi_player
//!   rtc-zig run ch03/04_avi_player -- --frame 1
//!   rtc-zig run ch03/04_avi_player -- --keyframes
//!   rtc-zig run ch03/04_avi_player -- --file testdata/rtcbook/ch03/04_AVIPlayer/example.avi

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const avi = @import("../../file/avi.zig");

const max_bytes: usize = 512 * 1024 * 1024;
const default_path = "testdata/rtcbook/ch03/04_AVIPlayer/example.avi";

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const path = args.value(argv, "--file") orelse default_path;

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

    try writeSummary(ctx.stdout, path, data.len, &file);

    if (args.flag(argv, "--keyframes")) {
        try writeKeyframes(ctx.stdout, &file);
    }

    const index = try args.u32Value(argv, "--frame", 0);
    try writeFrame(ctx.stdout, &file, data, index);
}

fn writeSummary(writer: *std.Io.Writer, path: []const u8, size: usize, file: *const avi.File) !void {
    try writer.print("file      : {s}\n", .{path});
    try writer.print("size      : {d} bytes\n", .{size});
    try writer.print("container : RIFF/AVI, {d} stream(s)\n", .{file.streams.len});
    try writer.print("timing    : {d:.2} fps ({d} us/frame), {d} frames\n", .{
        file.fps(),
        file.micro_sec_per_frame,
        file.total_frames,
    });

    for (file.streams) |stream| {
        switch (stream.kind) {
            .video => try writer.print(
                "video     : id {d}, vids/{s}, {d}x{d}, {d} bpp, image {d}\n",
                .{ stream.id, &stream.handler, stream.width, stream.height, stream.bit_count, stream.image_size },
            ),
            .audio => try writer.print(
                "audio     : id {d}, auds, {d} Hz, {d} ch, {d} bit\n",
                .{ stream.id, stream.sample_rate, stream.channels, stream.bits_per_sample },
            ),
            .other => try writer.print(
                "stream    : id {d}, other/{s}\n",
                .{ stream.id, &stream.handler },
            ),
        }
    }

    var min_size: usize = std.math.maxInt(usize);
    var max_size: usize = 0;
    for (file.frames) |frame| {
        min_size = @min(min_size, frame.size);
        max_size = @max(max_size, frame.size);
    }
    if (file.frames.len == 0) {
        min_size = 0;
    }

    try writer.print(
        "frames    : {d} video, {d} key frames, sizes {d}..{d} ({s})\n",
        .{
            file.frames.len,
            file.keyframeCount(),
            min_size,
            max_size,
            if (file.indexed) "from idx1" else "from the movi walk",
        },
    );
    try writer.print("movi base : {d} (idx1 offsets are relative to this)\n", .{file.movi_base});
}

fn writeKeyframes(writer: *std.Io.Writer, file: *const avi.File) !void {
    try writer.writeAll("\nkey frames:\n");
    var index: usize = 0;
    for (file.frames) |frame| {
        if (frame.keyframe) {
            try writer.print("  frame {d:<5} offset {d:<8} {d} bytes\n", .{
                index,
                frame.offset,
                frame.size,
            });
        }
        index += 1;
    }
}

fn writeFrame(writer: *std.Io.Writer, file: *const avi.File, data: []const u8, index: u32) !void {
    const payload = file.frameData(data, index) orelse {
        try writer.print("\nframe {d} is out of range ({d} frames)\n", .{ index, file.frames.len });
        return;
    };
    const entry = file.frames[index];

    try writer.print("\nframe {d}   : {d} bytes at {d}, {s}\n", .{
        index,
        entry.size,
        entry.offset,
        if (entry.keyframe) "key frame" else "predicted",
    });

    const is_h264 = if (file.video_stream) |stream_index| blk: {
        const fourcc = file.streams[stream_index].compression;
        break :blk std.mem.eql(u8, &fourcc, "H264") or std.mem.eql(u8, &fourcc, "h264");
    } else false;

    if (is_h264) {
        try writeNalUnits(writer, payload);
    } else {
        try writer.writeAll("  (not H.264; no NAL units to list)\n");
    }
}

/// Splits Annex-B payloads and reports the NAL unit type. A full parser belongs
/// to the codec lessons; this is enough to prove the frame boundaries are right.
fn writeNalUnits(writer: *std.Io.Writer, payload: []const u8) !void {
    var offset: usize = 0;
    var index: usize = 0;

    while (offset + 3 <= payload.len) {
        const start_len = startCodeLength(payload, offset) orelse break;
        const unit_start = offset + start_len;

        var next = unit_start;
        while (next + 3 <= payload.len) : (next += 1) {
            if (startCodeLength(payload, next) != null) break;
        }
        const unit_end = if (next + 3 <= payload.len) next else payload.len;
        const size = unit_end - unit_start;

        if (size > 0) {
            const nal_type = payload[unit_start] & 0x1F;
            try writer.print("  nal {d:<3}: type {d:<3} {s:<10} {d} bytes\n", .{
                index,
                nal_type,
                nalTypeName(nal_type),
                size,
            });
        }

        offset = unit_end;
        index += 1;
    }
}

fn startCodeLength(data: []const u8, offset: usize) ?usize {
    if (offset + 4 <= data.len and
        data[offset] == 0 and data[offset + 1] == 0 and data[offset + 2] == 0 and data[offset + 3] == 1)
    {
        return 4;
    }
    if (offset + 3 <= data.len and
        data[offset] == 0 and data[offset + 1] == 0 and data[offset + 2] == 1)
    {
        return 3;
    }
    return null;
}

fn nalTypeName(nal_type: u8) []const u8 {
    return switch (nal_type) {
        1 => "slice",
        5 => "idr",
        6 => "sei",
        7 => "sps",
        8 => "pps",
        9 => "aud",
        else => "other",
    };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\AVI player: read the container and show how frames are stored.
        \\Reference: davidapp/rtcbook/ch03/04_AVIPlayer (an OpenCV wrapper; this reads the format)
        \\
        \\Usage:
        \\  rtc-zig run ch03/04_avi_player [options]
        \\
        \\Options:
        \\  --file <path>      AVI to read (default: testdata/rtcbook/ch03/04_AVIPlayer/example.avi)
        \\  --frame <n>        frame to inspect (default 0)
        \\  --keyframes        list the key frames
        \\
        \\The sample stream is H.264, so frames are shown as NAL units rather
        \\than decoded images. Decoding is covered by the ch6 lessons.
        \\
    );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "annex-b splitting matches the sample frame layout" {
    // SPS (5 bytes of payload), PPS (3), then an IDR slice (4).
    const payload = [_]u8{
        0, 0, 0,    1,    0x67, 0x10, 0x20, 0x30, 0x40,
        0, 0, 0,    1,    0x68, 0xEE, 0x3C, 0,    0,
        0, 1, 0x65, 0xAA, 0xBB, 0xCC,
    };

    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeNalUnits(&writer, &payload);

    try std.testing.expectEqualStrings(
        "  nal 0  : type 7   sps        5 bytes\n" ++
            "  nal 1  : type 8   pps        3 bytes\n" ++
            "  nal 2  : type 5   idr        4 bytes\n",
        buffer[0..writer.end],
    );
}

test "three byte start codes are accepted" {
    const payload = [_]u8{ 0, 0, 1, 0x41, 0x01, 0x02 };
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeNalUnits(&writer, &payload);

    try std.testing.expectEqualStrings(
        "  nal 0  : type 1   slice      3 bytes\n",
        buffer[0..writer.end],
    );
}
