//! Session metrics and picture quality measures.
//!
//! `Histogram` keeps latency samples and reports percentiles; `SessionReport`
//! turns raw counters into the rates used by the TOC ch10 project lesson group
//! (join success, stall ratio, frame delivery, bitrate). PSNR and SSIM work on
//! 8-bit grayscale planes; SSIM uses non-overlapping 8x8 blocks with the
//! standard constants.
//!
//! VMAF, PESQ and POLQA are deliberately not implemented: they need a trained
//! model, an ITU reference implementation or a commercial license. See
//! `ch10/03_quality_tools` and `doc/rtc/quality-external.md` for the external
//! acceptance flow.

const std = @import("std");

pub const Error = error{InvalidLength} || std.mem.Allocator.Error;

pub const Histogram = struct {
    gpa: std.mem.Allocator,
    samples: std.ArrayList(f64),

    pub fn init(gpa: std.mem.Allocator) Histogram {
        return .{ .gpa = gpa, .samples = .empty };
    }

    pub fn deinit(self: *Histogram) void {
        self.samples.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn record(self: *Histogram, value: f64) !void {
        try self.samples.append(self.gpa, value);
    }

    pub fn count(self: *const Histogram) usize {
        return self.samples.items.len;
    }

    pub fn average(self: *const Histogram) f64 {
        if (self.samples.items.len == 0) return 0;
        var total: f64 = 0;
        for (self.samples.items) |sample| total += sample;
        return total / @as(f64, @floatFromInt(self.samples.items.len));
    }

    pub fn min(self: *const Histogram) f64 {
        if (self.samples.items.len == 0) return 0;
        var result = self.samples.items[0];
        for (self.samples.items[1..]) |sample| result = @min(result, sample);
        return result;
    }

    pub fn max(self: *const Histogram) f64 {
        if (self.samples.items.len == 0) return 0;
        var result = self.samples.items[0];
        for (self.samples.items[1..]) |sample| result = @max(result, sample);
        return result;
    }

    /// Nearest-rank percentile. `p` is in 0..100.
    pub fn percentile(self: *const Histogram, p: f64) Error!f64 {
        if (self.samples.items.len == 0) return 0;
        const copy = try self.gpa.dupe(f64, self.samples.items);
        defer self.gpa.free(copy);
        std.sort.pdq(f64, copy, {}, std.sort.asc(f64));

        const clamped = std.math.clamp(p, 0, 100);
        const rank = @ceil(clamped / 100.0 * @as(f64, @floatFromInt(copy.len)));
        const index: usize = if (rank <= 1) 0 else @min(copy.len - 1, @as(usize, @intFromFloat(rank)) - 1);
        return copy[index];
    }
};

pub const SessionReport = struct {
    join_attempts: usize = 0,
    join_successes: usize = 0,
    media_seconds: f64 = 0,
    stalled_seconds: f64 = 0,
    freezes: usize = 0,
    frames_expected: usize = 0,
    frames_delivered: usize = 0,
    bytes_sent: usize = 0,

    pub fn successRate(self: SessionReport) f64 {
        if (self.join_attempts == 0) return 0;
        return @as(f64, @floatFromInt(self.join_successes)) /
            @as(f64, @floatFromInt(self.join_attempts));
    }

    pub fn stallRatio(self: SessionReport) f64 {
        if (self.media_seconds == 0) return 0;
        return self.stalled_seconds / self.media_seconds;
    }

    pub fn frameDeliveryRate(self: SessionReport) f64 {
        if (self.frames_expected == 0) return 0;
        return @as(f64, @floatFromInt(self.frames_delivered)) /
            @as(f64, @floatFromInt(self.frames_expected));
    }

    pub fn bitrateKbps(self: SessionReport) f64 {
        if (self.media_seconds == 0) return 0;
        return @as(f64, @floatFromInt(self.bytes_sent)) * 8.0 / 1000.0 / self.media_seconds;
    }
};

/// Peak signal-to-noise ratio for 8-bit samples. Identical inputs return
/// infinity.
pub fn psnr(a: []const u8, b: []const u8) Error!f64 {
    if (a.len != b.len or a.len == 0) return error.InvalidLength;

    var squared_error: f64 = 0;
    for (a, b) |x, y| {
        const difference = @as(f64, @floatFromInt(x)) - @as(f64, @floatFromInt(y));
        squared_error += difference * difference;
    }
    const mse = squared_error / @as(f64, @floatFromInt(a.len));
    if (mse == 0) return std.math.inf(f64);
    return 10.0 * std.math.log10(255.0 * 255.0 / mse);
}

/// Structural similarity over non-overlapping 8x8 blocks. Both planes must be
/// at least 8x8; edges that do not fill a block are ignored.
pub fn ssim(a: []const u8, b: []const u8, width: usize, height: usize) Error!f64 {
    if (width < 8 or height < 8) return error.InvalidLength;
    if (a.len != width * height or b.len != width * height) return error.InvalidLength;

    const c1 = 6.5025; // (0.01 * 255)^2
    const c2 = 58.5225; // (0.03 * 255)^2

    var total: f64 = 0;
    var blocks: usize = 0;

    var block_y: usize = 0;
    while (block_y + 8 <= height) : (block_y += 8) {
        var block_x: usize = 0;
        while (block_x + 8 <= width) : (block_x += 8) {
            var sum_x: f64 = 0;
            var sum_y: f64 = 0;
            var sum_xx: f64 = 0;
            var sum_yy: f64 = 0;
            var sum_xy: f64 = 0;

            for (0..8) |row| {
                const offset = (block_y + row) * width + block_x;
                for (0..8) |column| {
                    const x = @as(f64, @floatFromInt(a[offset + column]));
                    const y = @as(f64, @floatFromInt(b[offset + column]));
                    sum_x += x;
                    sum_y += y;
                    sum_xx += x * x;
                    sum_yy += y * y;
                    sum_xy += x * y;
                }
            }

            const n = 64.0;
            const mean_x = sum_x / n;
            const mean_y = sum_y / n;
            const variance_x = sum_xx / n - mean_x * mean_x;
            const variance_y = sum_yy / n - mean_y * mean_y;
            const covariance = sum_xy / n - mean_x * mean_y;

            const numerator = (2 * mean_x * mean_y + c1) * (2 * covariance + c2);
            const denominator = (mean_x * mean_x + mean_y * mean_y + c1) * (variance_x + variance_y + c2);
            total += numerator / denominator;
            blocks += 1;
        }
    }

    return total / @as(f64, @floatFromInt(blocks));
}

test "histogram reports nearest-rank percentiles" {
    const gpa = std.testing.allocator;
    var histogram = Histogram.init(gpa);
    defer histogram.deinit();

    for (1..101) |value| try histogram.record(@floatFromInt(value));
    try std.testing.expectEqual(@as(usize, 100), histogram.count());
    try std.testing.expectApproxEqAbs(@as(f64, 50.5), histogram.average(), 0.0001);
    try std.testing.expectEqual(@as(f64, 50), try histogram.percentile(50));
    try std.testing.expectEqual(@as(f64, 95), try histogram.percentile(95));
    try std.testing.expectEqual(@as(f64, 100), try histogram.percentile(100));
    try std.testing.expectEqual(@as(f64, 1), try histogram.percentile(0));
}

test "session report computes rates" {
    const report = SessionReport{
        .join_attempts = 100,
        .join_successes = 95,
        .media_seconds = 60,
        .stalled_seconds = 6,
        .freezes = 4,
        .frames_expected = 1800,
        .frames_delivered = 1710,
        .bytes_sent = 9_000_000,
    };
    try std.testing.expectApproxEqAbs(@as(f64, 0.95), report.successRate(), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), report.stallRatio(), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.95), report.frameDeliveryRate(), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 1200), report.bitrateKbps(), 0.0001);
}

test "PSNR matches the Python cross-check" {
    const flat: [16]u8 = @splat(0);
    const tens: [16]u8 = @splat(10);
    try std.testing.expectApproxEqAbs(@as(f64, 28.130803608679106), try psnr(&flat, &tens), 0.0001);

    var ramp: [64]u8 = undefined;
    var ramp_plus: [64]u8 = undefined;
    for (&ramp, 0..) |*value, index| value.* = @intCast(index);
    for (&ramp_plus, 0..) |*value, index| value.* = @intCast(index + 1);
    try std.testing.expectApproxEqAbs(@as(f64, 48.1308036086791), try psnr(&ramp, &ramp_plus), 0.0001);
    try std.testing.expect(std.math.isInf(try psnr(&ramp, &ramp)));
}

test "SSIM matches the Python cross-check" {
    var ramp: [64]u8 = undefined;
    var ramp_plus: [64]u8 = undefined;
    var reversed: [64]u8 = undefined;
    for (&ramp, 0..) |*value, index| value.* = @intCast(index);
    for (&ramp_plus, 0..) |*value, index| value.* = @intCast(index + 1);
    for (&reversed, 0..) |*value, index| value.* = @intCast(63 - index);

    try std.testing.expectApproxEqAbs(@as(f64, 1.0), try ssim(&ramp, &ramp, 8, 8), 0.000001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9995133825871259), try ssim(&ramp, &ramp_plus, 8, 8), 0.000001);
    try std.testing.expectApproxEqAbs(@as(f64, -0.8420493304859162), try ssim(&ramp, &reversed, 8, 8), 0.000001);
}

test "quality measures reject mismatched planes" {
    const short: [10]u8 = @splat(0);
    const longer: [16]u8 = @splat(0);
    try std.testing.expectError(error.InvalidLength, psnr(&short, &longer));
    try std.testing.expectError(error.InvalidLength, ssim(&longer, &longer, 4, 4));
}
