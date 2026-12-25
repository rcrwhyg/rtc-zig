//! Emit assets for external quality tools: a Y4M video pair for VMAF/PSNR and
//! a 16 kHz WAV pair for PESQ.
//!
//! This project does not implement VMAF, PESQ or POLQA. VMAF is a trained
//! model, PESQ ships as an ITU-T reference implementation, and POLQA is
//! licensed; re-deriving any of them would produce numbers that cannot be
//! compared with the industry. Instead this lesson writes a deterministic
//! reference/distorted pair and `doc/rtc/quality-external.md` gives the exact
//! external commands, so the scores come from the real tools.
//!
//! Video: 640x360, 30 fps, I420 Y4M. The reference has a gradient, a moving
//! disc, a checkerboard and a striped band; the distorted copy is blurred,
//! noised and has a moving flat block that stands in for packet-loss
//! concealment.
//!
//! Audio: 16 kHz mono S16, 3 s chirp with a syllabic envelope; the distorted
//! copy adds a 15 ms echo, a one-pole low-pass and noise.
//!
//!   rtc-zig run ch10/03_quality_tools
//!   rtc-zig run ch10/03_quality_tools -- --out sample --frames 60

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const metrics = @import("../../rtc/metrics.zig");
const wav = @import("../../audio/wav.zig");
const audio_format = @import("../../audio/format.zig");

const fps = 30;
const audio_rate = 16_000;
const audio_seconds = 3;
const audio_samples = audio_rate * audio_seconds;
const echo_delay = 240; // 15 ms at 16 kHz

const Lcg = struct {
    state: u32,

    fn next(self: *Lcg) u32 {
        self.state = self.state *% 1_664_525 +% 1_013_904_223;
        return self.state;
    }
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const requested_width = try args.u32Value(argv, "--width", 640);
    const requested_height = try args.u32Value(argv, "--height", 360);
    const width: usize = @max((requested_width & ~@as(u32, 1)), 16);
    const height: usize = @max((requested_height & ~@as(u32, 1)), 16);
    const frames: usize = @max(try args.u32Value(argv, "--frames", 30), 1);
    const prefix = args.value(argv, "--out") orelse "quality";

    const gpa = ctx.gpa;
    const luma_size = width * height;
    const chroma_size = (width / 2) * (height / 2);

    const reference_y = try gpa.alloc(u8, luma_size);
    defer gpa.free(reference_y);
    const distorted_y = try gpa.alloc(u8, luma_size);
    defer gpa.free(distorted_y);
    const chroma = try gpa.alloc(u8, chroma_size);
    defer gpa.free(chroma);
    @memset(chroma, 128); // neutral chroma: luma-only content

    var reference_y4m: std.ArrayList(u8) = .empty;
    defer reference_y4m.deinit(gpa);
    var distorted_y4m: std.ArrayList(u8) = .empty;
    defer distorted_y4m.deinit(gpa);

    const header = try std.fmt.allocPrint(
        gpa,
        "YUV4MPEG2 W{d} H{d} F{d}:1 Ip A1:1 C420jpeg\n",
        .{ width, height, fps },
    );
    defer gpa.free(header);
    try reference_y4m.appendSlice(gpa, header);
    try distorted_y4m.appendSlice(gpa, header);

    var psnr_sum: f64 = 0;
    var squared_error_sum: u64 = 0;
    var frame: usize = 0;
    while (frame < frames) : (frame += 1) {
        fillReference(reference_y, width, height, frame);
        makeDistorted(reference_y, distorted_y, width, height, frame);
        try appendFrame(gpa, &reference_y4m, reference_y, chroma);
        try appendFrame(gpa, &distorted_y4m, distorted_y, chroma);
        psnr_sum += try metrics.psnr(reference_y, distorted_y);
        squared_error_sum += squaredError(reference_y, distorted_y);
    }

    // --- Audio pair -------------------------------------------------------
    const reference_pcm = try gpa.alloc(u8, audio_samples * 2);
    defer gpa.free(reference_pcm);
    const distorted_pcm = try gpa.alloc(u8, audio_samples * 2);
    defer gpa.free(distorted_pcm);
    makeAudio(reference_pcm, distorted_pcm);

    const audio_spec = audio_format.AudioFormat{
        .sample_rate = audio_rate,
        .channels = 1,
        .sample_format = .s16,
    };
    const reference_wav = try wav.encodePcm(gpa, audio_spec, reference_pcm);
    defer gpa.free(reference_wav);
    const distorted_wav = try wav.encodePcm(gpa, audio_spec, distorted_pcm);
    defer gpa.free(distorted_wav);

    // --- Report and write -------------------------------------------------
    try ctx.stdout.print(
        "video  : {d}x{d}, {d} frames @ {d} fps, I420 Y4M (luma-only content)\n",
        .{ width, height, frames, fps },
    );
    try ctx.stdout.print(
        "psnr   : per-frame mean {d:.2} dB, sequence {d:.2} dB over {d} frames\n",
        .{
            psnr_sum / @as(f64, @floatFromInt(frames)),
            sequencePsnr(squared_error_sum, luma_size * frames),
            frames,
        },
    );
    try ctx.stdout.print(
        "audio  : {d} Hz mono S16, {d} s, echo {d} samples + low-pass + noise\n",
        .{ audio_rate, audio_seconds, echo_delay },
    );

    try writeAsset(ctx, prefix, "ref.y4m", reference_y4m.items);
    try writeAsset(ctx, prefix, "dist.y4m", distorted_y4m.items);
    try writeAsset(ctx, prefix, "ref.wav", reference_wav);
    try writeAsset(ctx, prefix, "dist.wav", distorted_wav);

    try ctx.stdout.print(
        "next   : ffmpeg -i {s}_ref.y4m -i {s}_dist.y4m -lavfi libvmaf -f null -\n",
        .{ prefix, prefix },
    );
    try ctx.stdout.writeAll(
        "         see doc/rtc/quality-external.md for VMAF, PSNR and PESQ commands\n",
    );
}

/// Gradient + moving disc + checkerboard + diagonal stripes. Everything is
/// deterministic and depends only on the frame index.
fn fillReference(luma: []u8, width: usize, height: usize, frame: usize) void {
    const radius: isize = 24;
    const travel = if (width > 96) width - 96 else 1;
    const center_x: isize = @intCast(48 + (frame * 7) % travel);
    const center_y: isize = @intCast(height / 2);

    var y: usize = 0;
    while (y < height) : (y += 1) {
        var x: usize = 0;
        while (x < width) : (x += 1) {
            var value: u32 = @intCast((x * 255 / width + y * 255 / height) / 2);

            // High-frequency checkerboard, fixed position.
            if (x >= width / 2 and x < width / 2 + 96 and y >= 24 and y < 120) {
                value = if (((x / 8) + (y / 8)) % 2 == 0) 220 else 40;
            }

            // Diagonal stripes near the bottom, shifting every frame.
            if (height > 64 and y >= height - 64) {
                value = if ((x + y + frame * 3) % 6 < 3) 90 else 200;
            }

            // Moving disc.
            const dx = center_x - @as(isize, @intCast(x));
            const dy = center_y - @as(isize, @intCast(y));
            if (dx * dx + dy * dy < radius * radius) value = 235;

            luma[y * width + x] = @intCast(@min(value, 255));
        }
    }
}

/// 3x3 box blur + uniform noise + a flat block, comparable to a decoder with
/// concealment and some compression noise.
fn makeDistorted(
    reference: []const u8,
    distorted: []u8,
    width: usize,
    height: usize,
    frame: usize,
) void {
    var random = Lcg{ .state = 0x9E37_79B9 +% @as(u32, @intCast(frame)) };
    const block_size = @min(@min(width, height), 48);
    const block_x = (frame * 9) % @max(width - block_size, 1);
    const block_y = @min(64, @max(height, 1) - block_size);

    var y: usize = 0;
    while (y < height) : (y += 1) {
        var x: usize = 0;
        while (x < width) : (x += 1) {
            var sum: u32 = 0;
            var dy: isize = -1;
            while (dy <= 1) : (dy += 1) {
                var dx: isize = -1;
                while (dx <= 1) : (dx += 1) {
                    const raw_y = @as(isize, @intCast(y)) + dy;
                    const raw_x = @as(isize, @intCast(x)) + dx;
                    const sample_y: usize = @intCast(std.math.clamp(raw_y, 0, @as(isize, @intCast(height - 1))));
                    const sample_x: usize = @intCast(std.math.clamp(raw_x, 0, @as(isize, @intCast(width - 1))));
                    sum += reference[sample_y * width + sample_x];
                }
            }
            var value: i32 = @intCast(sum / 9);
            value += @as(i32, @intCast(random.next() % 13)) - 6;

            if (x >= block_x and x < block_x + block_size and
                y >= block_y and y < block_y + block_size)
            {
                value = 128;
            }

            distorted[y * width + x] = @intCast(std.math.clamp(value, 0, 255));
        }
    }
}

/// Chirp with a syllabic envelope. Not speech, but it exercises the same
/// time/frequency regions; use real recordings for meaningful PESQ scores.
fn makeAudio(reference: []u8, distorted: []u8) void {
    var phase_state: f64 = 0.75;
    var random = Lcg{ .state = 0x1234_5678 };

    var index: usize = 0;
    while (index < audio_samples) : (index += 1) {
        const t = @as(f64, @floatFromInt(index)) / @as(f64, audio_rate);
        const duration = @as(f64, audio_seconds);
        const phase = 2.0 * std.math.pi *
            (180.0 * t + (3200.0 - 180.0) * t * t / (2.0 * duration));
        const envelope = 0.5 - 0.5 * @cos(2.0 * std.math.pi * 3.0 * t);
        const value = 0.35 * envelope * (@sin(phase) +
            0.5 * @sin(2.0 * phase) +
            0.25 * @sin(3.0 * phase));
        const sample: i16 = @intFromFloat(std.math.clamp(value, -1.0, 1.0) * 32767.0);
        writeI16(reference, index, sample);

        // Echo, one-pole low-pass, then additive noise.
        var mixed: f64 = 0.8 * @as(f64, @floatFromInt(sample));
        if (index >= echo_delay) {
            mixed += 0.2 * @as(f64, @floatFromInt(readI16(reference, index - echo_delay)));
        }
        phase_state = 0.75 * phase_state + 0.25 * mixed;
        const noise = (@as(f64, @floatFromInt(random.next() % 2001)) - 1000.0) / 32768.0 * 32767.0;
        const degraded: i16 = @intFromFloat(std.math.clamp(
            phase_state + noise,
            -32768.0,
            32767.0,
        ));
        writeI16(distorted, index, degraded);
    }
}

fn squaredError(a: []const u8, b: []const u8) u64 {
    var sum: u64 = 0;
    for (a, b) |left, right| {
        const difference: i32 = @as(i32, left) - @as(i32, right);
        sum += @intCast(difference * difference);
    }
    return sum;
}

/// PSNR from the summed squared error of the whole sequence, which is what
/// ffmpeg's `psnr` filter reports (unlike the mean of per-frame PSNR).
fn sequencePsnr(squared_error: u64, sample_count: usize) f64 {
    if (squared_error == 0) return std.math.inf(f64);
    const mse = @as(f64, @floatFromInt(squared_error)) /
        @as(f64, @floatFromInt(sample_count));
    return 10.0 * std.math.log10(255.0 * 255.0 / mse);
}

fn readI16(bytes: []const u8, index: usize) i16 {
    return std.mem.readInt(i16, bytes[index * 2 ..][0..2], .little);
}

fn writeI16(bytes: []u8, index: usize, value: i16) void {
    std.mem.writeInt(i16, bytes[index * 2 ..][0..2], value, .little);
}

fn appendFrame(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    luma: []const u8,
    chroma: []const u8,
) std.mem.Allocator.Error!void {
    try list.appendSlice(gpa, "FRAME\n");
    try list.appendSlice(gpa, luma);
    try list.appendSlice(gpa, chroma);
    try list.appendSlice(gpa, chroma);
}

fn writeAsset(ctx: Context, prefix: []const u8, suffix: []const u8, data: []const u8) !void {
    const path = try std.fmt.allocPrint(ctx.gpa, "{s}_{s}", .{ prefix, suffix });
    defer ctx.gpa.free(path);

    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err| {
        try ctx.stdout.print("cannot write '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    try ctx.stdout.print("wrote  : {s} ({d} B, sha256 {x:0>2}{x:0>2}{x:0>2}{x:0>2}..)\n", .{
        path,
        data.len,
        digest[0],
        digest[1],
        digest[2],
        digest[3],
    });
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Write a Y4M video pair and a WAV audio pair for VMAF, ffmpeg PSNR
        \\and PESQ. The scores come from those tools, not from this project.
        \\
        \\Usage:
        \\  rtc-zig run ch10/03_quality_tools [options]
        \\
        \\Options:
        \\  --out <prefix>    Output prefix (default "quality")
        \\  --width <n>       Video width, rounded down to even (default 640)
        \\  --height <n>      Video height, rounded down to even (default 360)
        \\  --frames <n>      Frame count (default 30)
        \\
        \\See doc/rtc/quality-external.md for the external commands.
        \\
    );
}

test "y4m framing and luma-only distortion" {
    const gpa = std.testing.allocator;
    const width: usize = 32;
    const height: usize = 32;
    const luma_size = width * height;
    const chroma_size = (width / 2) * (height / 2);

    const reference = try gpa.alloc(u8, luma_size);
    defer gpa.free(reference);
    const distorted = try gpa.alloc(u8, luma_size);
    defer gpa.free(distorted);
    const chroma = try gpa.alloc(u8, chroma_size);
    defer gpa.free(chroma);
    @memset(chroma, 128);

    fillReference(reference, width, height, 0);
    makeDistorted(reference, distorted, width, height, 0);

    // Same frame through both paths is identical and has infinite PSNR.
    const copy = try gpa.dupe(u8, reference);
    defer gpa.free(copy);
    try std.testing.expect(std.math.isInf(try metrics.psnr(reference, copy)));
    const value = try metrics.psnr(reference, distorted);
    try std.testing.expect(value > 0 and value < 60);

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try appendFrame(gpa, &list, reference, chroma);
    try std.testing.expectEqualSlices(u8, "FRAME\n", list.items[0..6]);
    try std.testing.expectEqual(6 + luma_size + 2 * chroma_size, list.items.len);
}
