//! Jitter buffer trade-off (book ch08 / 8.3).
//!
//! 300 frames are sent every 20 ms with 5% loss and 0-44 ms of jitter, which
//! reorders some of them. The lesson plays the same arrivals through a fixed
//! 20 ms buffer and an adaptive one, and compares stalls, late frames and
//! latency.
//!
//!   rtc-zig run ch08/02_jitter_buffer

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const jitter_buffer = @import("../../rtc/jitter_buffer.zig");

const frame_count: usize = 300;
const frame_interval_ms: f64 = 20;
const drop_every: usize = 20;
const max_jitter_ms: u32 = 45;
const tick_ms: f64 = 20;

const Lcg = struct {
    state: u32 = 0x1234_5678,

    fn next(self: *Lcg) u32 {
        self.state = self.state *% 1_664_525 +% 1_013_904_223;
        return self.state;
    }

    fn below(self: *Lcg, limit: u32) u32 {
        return (self.next() >> 8) % limit;
    }
};

const Arrival = struct {
    arrival_ms: f64,
    index: usize,
};

const Summary = struct {
    received: usize,
    delivered: usize,
    late: usize,
    lost: usize,
    stalls: usize,
    max_wait_ms: f64,
    final_delay_ms: f64,
    average_latency_ms: f64,
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    // --- Generate arrivals -------------------------------------------------
    var arrivals: std.ArrayList(Arrival) = .empty;
    defer arrivals.deinit(gpa);

    var random = Lcg{};
    var send_times: [frame_count]f64 = undefined;
    var sent: usize = 0;
    var dropped: usize = 0;

    for (0..frame_count) |index| {
        const send_ms = @as(f64, @floatFromInt(index)) * frame_interval_ms;
        send_times[index] = send_ms;

        if (index % drop_every == drop_every - 1) {
            dropped += 1;
            continue;
        }

        const jitter = @as(f64, @floatFromInt(random.below(max_jitter_ms)));
        try arrivals.append(gpa, .{ .arrival_ms = send_ms + 5 + jitter, .index = index });
        sent += 1;
    }
    std.sort.pdq(Arrival, arrivals.items, {}, lessArrival);

    try ctx.stdout.print("frames {d}, sent {d}, dropped {d}, jitter 0-{d} ms, interval {d:.0} ms\n\n", .{
        frame_count,
        sent,
        dropped,
        max_jitter_ms - 1,
        frame_interval_ms,
    });

    // --- Play the same arrivals through two buffers ------------------------
    var fixed = jitter_buffer.Buffer.init(gpa, 0, 20, frame_interval_ms);
    fixed.adaptive = false;
    defer fixed.deinit();
    var adaptive = jitter_buffer.Buffer.init(gpa, 0, 20, frame_interval_ms);
    defer adaptive.deinit();

    var fixed_summary = Summary{
        .received = 0,
        .delivered = 0,
        .late = 0,
        .lost = 0,
        .stalls = 0,
        .max_wait_ms = 0,
        .final_delay_ms = 0,
        .average_latency_ms = 0,
    };
    var adaptive_summary = fixed_summary;

    var cursor: usize = 0;
    var fixed_latency: f64 = 0;
    var adaptive_latency: f64 = 0;

    var now: f64 = 0;
    const end_ms = @as(f64, @floatFromInt(frame_count)) * frame_interval_ms + 400;
    while (now <= end_ms) : (now += tick_ms) {
        while (cursor < arrivals.items.len and arrivals.items[cursor].arrival_ms <= now) {
            const arrival = arrivals.items[cursor];
            var payload: [8]u8 = undefined;
            std.mem.writeInt(u64, &payload, @intCast(arrival.index), .big);

            try fixed.insert(@intCast(arrival.index), arrival.arrival_ms, &payload);
            try adaptive.insert(@intCast(arrival.index), arrival.arrival_ms, &payload);
            cursor += 1;
        }

        if (fixed.pop(now)) |frame_value| {
            var frame = frame_value;
            defer frame.deinit(gpa);
            fixed_latency += now - send_times[frame.sequence];
        }
        if (adaptive.pop(now)) |frame_value| {
            var frame = frame_value;
            defer frame.deinit(gpa);
            adaptive_latency += now - send_times[frame.sequence];
        }
    }

    fixed_summary.received = fixed.stats.received;
    fixed_summary.delivered = fixed.stats.delivered;
    fixed_summary.late = fixed.stats.late;
    fixed_summary.lost = fixed.stats.lost;
    fixed_summary.stalls = fixed.stats.stalls;
    fixed_summary.max_wait_ms = fixed.stats.max_wait_ms;
    fixed_summary.final_delay_ms = fixed.target_delay_ms;
    fixed_summary.average_latency_ms = if (fixed.stats.delivered > 0)
        fixed_latency / @as(f64, @floatFromInt(fixed.stats.delivered))
    else
        0;

    adaptive_summary.received = adaptive.stats.received;
    adaptive_summary.delivered = adaptive.stats.delivered;
    adaptive_summary.late = adaptive.stats.late;
    adaptive_summary.lost = adaptive.stats.lost;
    adaptive_summary.stalls = adaptive.stats.stalls;
    adaptive_summary.max_wait_ms = adaptive.stats.max_wait_ms;
    adaptive_summary.final_delay_ms = adaptive.target_delay_ms;
    adaptive_summary.average_latency_ms = if (adaptive.stats.delivered > 0)
        adaptive_latency / @as(f64, @floatFromInt(adaptive.stats.delivered))
    else
        0;

    try printSummary(ctx, "fixed 20 ms", fixed_summary);
    try printSummary(ctx, "adaptive   ", adaptive_summary);
}

fn printSummary(ctx: Context, label: []const u8, summary: Summary) !void {
    try ctx.stdout.print(
        "{s}: received {d}, delivered {d}, late {d}, lost {d}, stalls {d}, max wait {d:.1} ms, final delay {d:.0} ms, avg latency {d:.1} ms\n",
        .{
            label,
            summary.received,
            summary.delivered,
            summary.late,
            summary.lost,
            summary.stalls,
            summary.max_wait_ms,
            summary.final_delay_ms,
            summary.average_latency_ms,
        },
    );
}

fn lessArrival(_: void, a: Arrival, b: Arrival) bool {
    return a.arrival_ms < b.arrival_ms;
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Play 300 jittered frames through a fixed and an adaptive jitter
        \\buffer and compare stalls, late frames and latency.
        \\
        \\Usage:
        \\  rtc-zig run ch08/02_jitter_buffer
        \\
    );
}
