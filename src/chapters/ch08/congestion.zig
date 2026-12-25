//! Congestion control over a simulated bottleneck (book ch08 / 8.1).
//!
//! A paced sender feeds a 2 Mbit/s link with a 200 ms queue; the capacity
//! drops to 1 Mbit/s halfway through. Feedback every 100 ms carries a delay
//! trend and a loss fraction. The lesson runs the combined controller and a
//! loss-only controller and prints their targets, queue occupancy and loss.
//!
//!   rtc-zig run ch08/01_congestion

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const congestion = @import("../../rtc/congestion.zig");
const pacer = @import("../../rtc/pacer.zig");

const step_ms: f64 = 10;
const duration_ms: f64 = 16_000;
const packet_bytes: usize = 1200;
const base_delay_ms: f64 = 30;
const feedback_ms: f64 = 100;
const capacity_high_bps: f64 = 2_000_000;
const capacity_low_bps: f64 = 1_000_000;
const capacity_change_ms: f64 = 8000;
const queue_limit_ms: f64 = 200;

const Scenario = struct {
    label: []const u8,
    use_delay: bool,
    use_loss: bool,
};

const Result = struct {
    sent: usize,
    received: usize,
    dropped: usize,
    max_queue_ms: f64,
    average_target_bps: f64,
    final_target_bps: f64,
    overuse: usize,
    underuse: usize,
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    try ctx.stdout.writeAll("link: 2 Mbit/s -> 1 Mbit/s at 8 s, 30 ms base delay, 200 ms queue\n\n");

    const combined = try simulate(ctx, .{ .label = "delay+loss", .use_delay = true, .use_loss = true }, true);
    const loss_only = try simulate(ctx, .{ .label = "loss only", .use_delay = false, .use_loss = true }, false);

    try ctx.stdout.writeAll("\nSummary\n");
    try printResult(ctx, "delay+loss", combined);
    try printResult(ctx, "loss only", loss_only);
}

fn simulate(ctx: Context, scenario: Scenario, verbose: bool) !Result {
    var estimator = congestion.BandwidthEstimator.init(800_000);
    estimator.max_bps = 3_000_000;

    var delay = congestion.DelayEstimator{};
    var limiter = pacer.Pacer.init(estimator.target_bps);

    var queue_bytes: f64 = 0;
    var max_queue_ms: f64 = 0;
    var sequence: u16 = 0;

    var sent: usize = 0;
    var received: usize = 0;
    var dropped: usize = 0;
    var window_sent: usize = 0;
    var window_received: usize = 0;

    var pending_signal: congestion.Signal = .normal;
    var last_observation: ?congestion.Observation = null;

    var overuse: usize = 0;
    var underuse: usize = 0;
    var target_time_integral: f64 = 0;
    var target_time: f64 = 0;

    if (verbose) {
        try ctx.stdout.print("{s}:\n", .{scenario.label});
        try ctx.stdout.writeAll("  time   capacity   target    queue   loss  slope    signal   decision\n");
    }

    var now: f64 = 0;
    var next_feedback: f64 = feedback_ms;
    var next_row: f64 = 2000;

    while (now <= duration_ms) : (now += step_ms) {
        const capacity_bps = if (now >= capacity_change_ms) capacity_low_bps else capacity_high_bps;
        const bytes_per_ms = capacity_bps / 8.0 / 1000.0;
        const queue_limit_bytes = bytes_per_ms * queue_limit_ms;

        // The queue drains at the link rate.
        queue_bytes = @max(0, queue_bytes - bytes_per_ms * step_ms);
        const queue_delay_ms = queue_bytes / bytes_per_ms;
        max_queue_ms = @max(max_queue_ms, queue_delay_ms);

        // Send whatever the pacer releases during this step.
        while (limiter.waitMs(now, packet_bytes) <= step_ms) {
            const departure = @max(now, limiter.schedule(now, packet_bytes));
            const ahead = queue_bytes;
            queue_bytes += @as(f64, @floatFromInt(packet_bytes));
            sent += 1;
            window_sent += 1;

            if (queue_bytes > queue_limit_bytes) {
                queue_bytes -= @as(f64, @floatFromInt(packet_bytes));
                dropped += 1;
            } else {
                received += 1;
                window_received += 1;

                const arrival = departure + ahead / bytes_per_ms + base_delay_ms;
                const observation = congestion.Observation{
                    .sequence = sequence,
                    .send_ms = departure,
                    .arrival_ms = arrival,
                };
                if (last_observation) |previous| {
                    const signal = delay.update(
                        observation.send_ms - previous.send_ms,
                        observation.arrival_ms - previous.arrival_ms,
                    );
                    if (signal != .normal) pending_signal = signal;
                }
                last_observation = observation;
            }
            sequence +%= 1;
        }

        if (now >= next_feedback) {
            const loss_fraction = if (window_sent == 0)
                0
            else
                @as(f64, @floatFromInt(window_sent - window_received)) / @as(f64, @floatFromInt(window_sent));

            const delay_signal: congestion.Signal = if (scenario.use_delay) pending_signal else .normal;
            const loss_value: f64 = if (scenario.use_loss) loss_fraction else 0;

            const update = estimator.onFeedback(delay_signal, loss_value);
            limiter.setRate(estimator.target_bps);

            switch (delay_signal) {
                .overuse => overuse += 1,
                .underuse => underuse += 1,
                .normal => {},
            }

            if (verbose and now >= next_row) {
                try ctx.stdout.print(
                    "  {d:.1}s   {d:.2} M   {d:.0} k   {d:.1} ms  {d:.1}%  {d:.1}  {s}  {s}\n",
                    .{
                        now / 1000,
                        capacity_bps / 1_000_000,
                        estimator.target_bps / 1000,
                        queue_delay_ms,
                        loss_fraction * 100,
                        delay.last_slope,
                        @tagName(delay_signal),
                        @tagName(update.decision),
                    },
                );
                next_row += 2000;
            }

            pending_signal = .normal;
            window_sent = 0;
            window_received = 0;
            next_feedback += feedback_ms;
        }

        if (now >= duration_ms - 2000) {
            target_time_integral += estimator.target_bps * step_ms;
            target_time += step_ms;
        }
    }

    return .{
        .sent = sent,
        .received = received,
        .dropped = dropped,
        .max_queue_ms = max_queue_ms,
        .average_target_bps = if (target_time > 0) target_time_integral / target_time else estimator.target_bps,
        .final_target_bps = estimator.target_bps,
        .overuse = overuse,
        .underuse = underuse,
    };
}

fn printResult(ctx: Context, label: []const u8, result: Result) !void {
    const loss = if (result.sent == 0)
        0
    else
        @as(f64, @floatFromInt(result.dropped)) / @as(f64, @floatFromInt(result.sent)) * 100;
    try ctx.stdout.print(
        "  {s}: sent {d}, received {d}, dropped {d} ({d:.1}%), max queue {d:.1} ms, target avg {d:.0} kbit/s (final {d:.0}), overuse {d}, underuse {d}\n",
        .{
            label,
            result.sent,
            result.received,
            result.dropped,
            loss,
            result.max_queue_ms,
            result.average_target_bps / 1000,
            result.final_target_bps / 1000,
            result.overuse,
            result.underuse,
        },
    );
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run a paced sender against a simulated bottleneck and print the
        \\target bitrate, queue delay and loss for delay+loss and loss-only.
        \\
        \\Usage:
        \\  rtc-zig run ch08/01_congestion
        \\
    );
}
