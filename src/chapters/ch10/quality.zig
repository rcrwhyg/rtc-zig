//! PSNR and SSIM on synthetic images (book ch10 / 10.2).
//!
//! A 64x64 grayscale image is distorted in four ways: additive noise, a
//! one-pixel shift, a 3x3 box blur and a 50% darkening. The lesson prints PSNR
//! and SSIM for each and can write PGM files for external tools.
//!
//!   rtc-zig run ch10/02_quality
//!   rtc-zig run ch10/02_quality -- --out quality

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const metrics = @import("../../rtc/metrics.zig");

const width: usize = 64;
const height: usize = 64;
const pixel_count = width * height;

const Lcg = struct {
    state: u32 = 0xC0FF_EE01,

    fn next(self: *Lcg) u32 {
        self.state = self.state *% 1_664_525 +% 1_013_904_223;
        return self.state;
    }
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    var base: [pixel_count]u8 = undefined;
    var noisy: [pixel_count]u8 = undefined;
    var shifted: [pixel_count]u8 = undefined;
    var blurred: [pixel_count]u8 = undefined;
    var dark: [pixel_count]u8 = undefined;
    var identical: [pixel_count]u8 = undefined;

    var random = Lcg{};
    for (0..height) |y| {
        for (0..width) |x| {
            const index = y * width + x;
            var value: i32 = @intCast((x * 3 + y * 2) % 256);

            const dx = @as(i32, @intCast(x)) - 32;
            const dy = @as(i32, @intCast(y)) - 32;
            if (dx * dx + dy * dy < 100) value = 240;

            base[index] = @intCast(std.math.clamp(value, 0, 255));
            identical[index] = base[index];

            const noise = @as(i32, @intCast(random.next() % 11)) - 5;
            noisy[index] = @intCast(std.math.clamp(value + noise, 0, 255));

            shifted[index] = base[y * width + (x + 1) % width];
            dark[index] = @intCast(@divTrunc(@as(i32, base[index]), 2));
        }
    }

    // 3x3 box blur with clamped edges.
    for (0..height) |y| {
        for (0..width) |x| {
            var sum: u32 = 0;
            for (0..3) |dy| {
                for (0..3) |dx| {
                    const raw_y = @as(isize, @intCast(y)) + @as(isize, @intCast(dy)) - 1;
                    const raw_x = @as(isize, @intCast(x)) + @as(isize, @intCast(dx)) - 1;
                    const sample_y: usize = @intCast(std.math.clamp(raw_y, 0, height - 1));
                    const sample_x: usize = @intCast(std.math.clamp(raw_x, 0, width - 1));
                    sum += base[sample_y * width + sample_x];
                }
            }
            blurred[y * width + x] = @intCast(sum / 9);
        }
    }

    try ctx.stdout.print("image {d}x{d}, grayscale, SSIM over 8x8 blocks\n\n", .{ width, height });
    try ctx.stdout.writeAll("distortion      PSNR       SSIM\n");

    try printQuality(ctx, "identical", &base, &identical);
    try printQuality(ctx, "noise +-5", &base, &noisy);
    try printQuality(ctx, "shift 1 px", &base, &shifted);
    try printQuality(ctx, "3x3 blur", &base, &blurred);
    try printQuality(ctx, "dark 50%", &base, &dark);

    if (args.value(argv, "--out")) |prefix| {
        try writePgm(ctx, prefix, "base", &base);
        try writePgm(ctx, prefix, "shifted", &shifted);
    }
}

fn printQuality(ctx: Context, label: []const u8, original: []const u8, distorted: []const u8) !void {
    const psnr_value = try metrics.psnr(original, distorted);
    const ssim_value = try metrics.ssim(original, distorted, width, height);

    if (std.math.isInf(psnr_value)) {
        try ctx.stdout.print("{s:<14}  inf        {d:.4}\n", .{ label, ssim_value });
    } else {
        try ctx.stdout.print("{s:<14}  {d:.2} dB  {d:.4}\n", .{ label, psnr_value, ssim_value });
    }
}

fn writePgm(ctx: Context, prefix: []const u8, suffix: []const u8, pixels: []const u8) !void {
    const gpa = ctx.gpa;
    const path = try std.fmt.allocPrint(gpa, "{s}_{s}.pgm", .{ prefix, suffix });
    defer gpa.free(path);

    const header = try std.fmt.allocPrint(gpa, "P5\n{d} {d}\n255\n", .{ width, height });
    defer gpa.free(header);

    const parts = [_][]const u8{ header, pixels };
    const file = try std.mem.concat(gpa, u8, &parts);
    defer gpa.free(file);

    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = file }) catch |err| {
        try ctx.stdout.print("cannot write '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };
    try ctx.stdout.print("wrote {s} ({d} bytes)\n", .{ path, file.len });
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Print PSNR and SSIM for four distortions of a synthetic image.
        \\
        \\Usage:
        \\  rtc-zig run ch10/02_quality [options]
        \\
        \\Options:
        \\  --out <prefix>   Write <prefix>_base.pgm and <prefix>_shifted.pgm
        \\
    );
}
