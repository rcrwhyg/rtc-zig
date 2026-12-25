//! Session metrics for two synthetic sessions (book ch10 / 10.1).
//!
//! Builds a healthy session and a degraded one, then prints join success,
//! join-time percentiles, stall ratio, frame delivery and bitrate. The numbers
//! are synthetic and deterministic so the lesson can be run repeatedly.
//!
//!   rtc-zig run ch10/01_metrics

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const metrics = @import("../../rtc/metrics.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    var good_joins = metrics.Histogram.init(gpa);
    defer good_joins.deinit();
    var bad_joins = metrics.Histogram.init(gpa);
    defer bad_joins.deinit();

    for (0..98) |index| try good_joins.record(200 + @as(f64, @floatFromInt(index % 5)) * 50);
    for (0..85) |index| try bad_joins.record(1000 + @as(f64, @floatFromInt(index % 7)) * 300);

    const good = metrics.SessionReport{
        .join_attempts = 100,
        .join_successes = 98,
        .media_seconds = 60,
        .stalled_seconds = 1.2,
        .freezes = 2,
        .frames_expected = 1800,
        .frames_delivered = 1790,
        .bytes_sent = 9_000_000,
    };
    const bad = metrics.SessionReport{
        .join_attempts = 100,
        .join_successes = 85,
        .media_seconds = 60,
        .stalled_seconds = 12,
        .freezes = 15,
        .frames_expected = 1800,
        .frames_delivered = 1500,
        .bytes_sent = 4_500_000,
    };

    try ctx.stdout.writeAll("scenario  success   join p50 / p95   stall   freezes  delivery  bitrate\n");
    try printReport(ctx, "good    ", good, &good_joins);
    try printReport(ctx, "degraded", bad, &bad_joins);

    try ctx.stdout.writeAll(
        "\nNotes: stall ratio is stalled media time / total media time; delivery counts\n" ++
            "rendered frames over expected frames; bitrate is payload bits / media time.\n",
    );
}

fn printReport(ctx: Context, label: []const u8, report: metrics.SessionReport, joins: *const metrics.Histogram) !void {
    const p50 = try joins.percentile(50);
    const p95 = try joins.percentile(95);
    try ctx.stdout.print(
        "{s}  {d:.1}%      {d:.0} / {d:.0} ms      {d:.1}%    {d}        {d:.1}%     {d:.0} kbit/s\n",
        .{
            label,
            report.successRate() * 100,
            p50,
            p95,
            report.stallRatio() * 100,
            report.freezes,
            report.frameDeliveryRate() * 100,
            report.bitrateKbps(),
        },
    );
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Print join success, join-time percentiles, stall ratio, frame
        \\delivery and bitrate for a healthy and a degraded session.
        \\
        \\Usage:
        \\  rtc-zig run ch10/01_metrics
        \\
    );
}
