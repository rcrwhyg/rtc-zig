//! Pipeline backpressure and drop policies (TOC ch09 / 9.2, project model).
//!
//! A 60 fps producer feeds a 20 fps consumer through a four-slot channel.
//! Three policies are compared: block (backpressure), drop-oldest (keep fresh
//! frames) and drop-newest (keep the queue as it was). The lesson reports
//! delivered frames, drops and end-to-end latency percentiles.
//!
//!   rtc-zig run ch09/01_pipeline

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const pipeline = @import("../../rtc/pipeline.zig");
const metrics = @import("../../rtc/metrics.zig");

const duration_ms: f64 = 12_000;
const producer_interval_ms: f64 = 1000.0 / 60.0;
const consumer_interval_ms: f64 = 50;
const slots: usize = 4;

const Frame = struct {
    sequence: u64,
    created_ms: f64,
};

const Result = struct {
    attempts: usize,
    accepted: usize,
    consumed: usize,
    dropped: usize,
    peak_pending: usize,
    p50_ms: f64,
    p95_ms: f64,
    max_ms: f64,
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    try ctx.stdout.print("producer 60 fps, consumer 20 fps, channel {d} slots, {d:.0} s\n\n", .{
        slots,
        duration_ms / 1000,
    });
    try ctx.stdout.writeAll("policy       attempts  accepted  consumed  dropped  peak  latency p50 / p95 / max\n");

    try printResult(ctx, "block       ", try simulate(ctx, .block));
    try printResult(ctx, "drop_oldest ", try simulate(ctx, .drop_oldest));
    try printResult(ctx, "drop_newest ", try simulate(ctx, .drop_newest));
}

fn simulate(ctx: Context, policy: pipeline.Policy) !Result {
    const gpa = ctx.gpa;
    var channel = try pipeline.Channel(Frame).init(gpa, slots, policy);
    defer channel.deinit();

    var latency = metrics.Histogram.init(gpa);
    defer latency.deinit();

    var now: f64 = 0;
    var next_produce: f64 = 0;
    var next_consume: f64 = consumer_interval_ms;
    var consume_index: usize = 0;
    var sequence: u64 = 0;
    var attempts: usize = 0;
    var consumed: usize = 0;

    while (now <= duration_ms) : (now += 5) {
        while (now >= next_produce) : (next_produce += producer_interval_ms) {
            attempts += 1;
            _ = channel.push(.{ .sequence = sequence, .created_ms = now });
            sequence += 1;
        }

        while (now >= next_consume) {
            // A little consumer jitter makes the percentiles meaningful.
            next_consume += 45 + @as(f64, @floatFromInt(consume_index % 3)) * 5;
            consume_index += 1;

            if (channel.pop()) |frame| {
                consumed += 1;
                try latency.record(now - frame.created_ms);
            }
        }
    }

    const counters = channel.stats();
    return .{
        .attempts = attempts,
        .accepted = counters.accepted,
        .consumed = consumed,
        .dropped = counters.dropped,
        .peak_pending = counters.peak_pending,
        .p50_ms = try latency.percentile(50),
        .p95_ms = try latency.percentile(95),
        .max_ms = latency.max(),
    };
}

fn printResult(ctx: Context, label: []const u8, result: Result) !void {
    try ctx.stdout.print(
        "{s}  {d}       {d}       {d}       {d}      {d}     {d:.0} / {d:.0} / {d:.0} ms\n",
        .{
            label,
            result.attempts,
            result.accepted,
            result.consumed,
            result.dropped,
            result.peak_pending,
            result.p50_ms,
            result.p95_ms,
            result.max_ms,
        },
    );
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Compare block, drop-oldest and drop-newest policies in a small
        \\producer/consumer pipeline and print latency percentiles.
        \\
        \\Usage:
        \\  rtc-zig run ch09/01_pipeline
        \\
    );
}
