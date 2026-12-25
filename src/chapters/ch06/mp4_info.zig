//! MP4 box and sample-table walk (book ch06 / 6.3.2).
//!
//! The lesson parses a non-fragmented MP4, expands `stts`/`stsc`/`stsz`/`stco`
//! into a flat sample list and prints the timing and payload layout. It does
//! not decode the samples; `codec/h264.zig` can decode H.264 once the AVCC
//! length-prefixed payloads are converted to Annex B.
//!
//!   rtc-zig run ch06/03_mp4_info
//!   rtc-zig run ch06/03_mp4_info -- --file testdata/mp4/tiny.mp4

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const mp4 = @import("../../file/mp4.zig");

const default_path = "testdata/mp4/tiny.mp4";
const max_bytes: usize = 256 * 1024 * 1024;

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

    var file = mp4.parse(ctx.gpa, data) catch |err| {
        try ctx.stdout.print("not a readable MP4: {s}\n", .{@errorName(err)});
        return;
    };
    defer file.deinit();

    try ctx.stdout.print("file    : {s} ({d} bytes)\n", .{ path, data.len });
    try ctx.stdout.print("brand   : {s} (minor {d})\n", .{ &file.brand, file.minor_version });
    try ctx.stdout.print("movie   : timescale {d}, duration {d} ({d:.3} s)\n", .{
        file.timescale,
        file.duration,
        seconds(file.duration, file.timescale),
    });
    try ctx.stdout.print("tracks  : {d}, samples {d}\n", .{
        file.tracks.len,
        file.totalSamples(),
    });

    var bad_offsets: usize = 0;
    var payload_bytes: u64 = 0;

    for (file.tracks, 0..) |track, index| {
        const track_seconds = seconds(track.duration, track.timescale);
        var keyframes: usize = 0;
        for (track.samples) |sample| {
            payload_bytes += sample.size;
            if (sample.keyframe) keyframes += 1;
            if (sample.offset + sample.size > data.len) bad_offsets += 1;
        }

        try ctx.stdout.print(
            "\ntrack {d}\n  id      : {d}\n  handler : {s}\n  codec   : {s}\n",
            .{ index, track.id, &track.handler, &track.codec },
        );
        if (track.width != 0 or track.height != 0) {
            try ctx.stdout.print("  size    : {d}x{d}\n", .{ track.width, track.height });
        }
        try ctx.stdout.print(
            "  time    : timescale {d}, duration {d} ({d:.3} s)\n",
            .{ track.timescale, track.duration, track_seconds },
        );
        try ctx.stdout.print("  samples : {d}, keyframes {d}\n", .{
            track.samples.len,
            keyframes,
        });

        if (track.samples.len > 0) {
            const first = track.samples[0];
            const last = track.samples[track.samples.len - 1];
            try ctx.stdout.print(
                "  first   : #1 offset {d}, size {d}, dts {d}, duration {d}{s}\n",
                .{
                    first.offset,
                    first.size,
                    first.dts,
                    first.duration,
                    if (first.keyframe) ", key" else "",
                },
            );
            try ctx.stdout.print(
                "  last    : #{d} offset {d}, size {d}, dts {d}, duration {d}{s}\n",
                .{
                    track.samples.len,
                    last.offset,
                    last.size,
                    last.dts,
                    last.duration,
                    if (last.keyframe) ", key" else "",
                },
            );

            var printed: usize = 0;
            try ctx.stdout.writeAll("  key at  :");
            for (track.samples, 0..) |sample, sample_index| {
                if (!sample.keyframe) continue;
                if (printed >= 12) {
                    try ctx.stdout.writeAll(" ...");
                    break;
                }
                try ctx.stdout.print(" {d}", .{sample_index + 1});
                printed += 1;
            }
            if (printed == 0) try ctx.stdout.writeAll(" none");
            try ctx.stdout.writeByte('\n');
        }
    }

    try ctx.stdout.print("\npayload : {d} bytes in samples\n", .{payload_bytes});
    if (bad_offsets == 0) {
        try ctx.stdout.writeAll("offsets : all sample ranges are inside the file\n");
    } else {
        try ctx.stdout.print("offsets : {d} sample ranges are outside the file\n", .{bad_offsets});
    }
    if (file.tracks.len == 0) {
        try ctx.stdout.writeAll("no playable tracks\n");
    }
}

fn seconds(duration: u64, timescale: u32) f64 {
    if (timescale == 0) return 0;
    return @as(f64, @floatFromInt(duration)) / @as(f64, @floatFromInt(timescale));
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Parse an MP4 file and print its tracks and sample table.
        \\
        \\Usage:
        \\  rtc-zig run ch06/03_mp4_info [options]
        \\
        \\Options:
        \\  --file <path>   MP4 to inspect (default: testdata/mp4/tiny.mp4)
        \\
    );
}
