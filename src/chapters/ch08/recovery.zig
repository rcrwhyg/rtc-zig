//! Error recovery: NACK retransmission vs XOR FEC (book ch08 / 8.4).
//!
//! 1000 packets run through two loss patterns: uniform 5% and bursts of five.
//! The lesson reports residual loss and overhead for no recovery, a NACK cache
//! (one RTT of latency) and 4+1 XOR FEC (25% overhead, no latency).
//!
//!   rtc-zig run ch08/03_recovery

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const recovery = @import("../../rtc/recovery.zig");

const packet_count: usize = 1000;
const packet_bytes: usize = 1200;
const fec_block: usize = 4;
const nack_capacity: usize = 256;
const retransmit_delay_ms: u32 = 50;

const Lcg = struct {
    state: u32 = 0x9E37_79B9,

    fn next(self: *Lcg) u32 {
        self.state = self.state *% 1_664_525 +% 1_013_904_223;
        return self.state;
    }

    fn below(self: *Lcg, limit: u32) u32 {
        return (self.next() >> 8) % limit;
    }
};

const Pattern = enum { uniform, burst };

const Outcome = struct {
    dropped: usize,
    residual: usize,
    overhead_packets: usize,
    latency_ms: u32,
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    try ctx.stdout.print("packets {d}, payload {d} B, NACK cache {d}, FEC {d}+1, RTT {d} ms\n\n", .{
        packet_count,
        packet_bytes,
        nack_capacity,
        fec_block,
        retransmit_delay_ms,
    });

    try runPattern(ctx, .uniform);
    try runPattern(ctx, .burst);
}

fn runPattern(ctx: Context, pattern: Pattern) !void {
    const gpa = ctx.gpa;

    var lost: [packet_count]bool = @splat(false);
    var random = Lcg{};
    var dropped: usize = 0;

    for (0..packet_count) |index| {
        const is_lost = switch (pattern) {
            .uniform => random.below(100) < 5,
            .burst => (index % 100) >= 20 and (index % 100) < 25,
        };
        lost[index] = is_lost;
        if (is_lost) dropped += 1;
    }

    const no_recovery = Outcome{
        .dropped = dropped,
        .residual = dropped,
        .overhead_packets = 0,
        .latency_ms = 0,
    };

    // --- NACK: keep the recent packets and answer every loss -----------------
    var cache = recovery.NackCache.init(gpa, nack_capacity);
    defer cache.deinit();

    var recovered_by_nack: usize = 0;
    for (0..packet_count) |index| {
        var payload: [packet_bytes]u8 = undefined;
        std.mem.writeInt(u32, payload[0..4], @intCast(index), .big);
        try cache.insert(@intCast(index), &payload);

        if (lost[index] and cache.lookup(@intCast(index)) != null) {
            recovered_by_nack += 1;
        }
    }

    const nack = Outcome{
        .dropped = dropped,
        .residual = dropped - recovered_by_nack,
        .overhead_packets = recovered_by_nack,
        .latency_ms = retransmit_delay_ms,
    };

    // --- XOR FEC: one parity per four data packets --------------------------
    var recovered_by_fec: usize = 0;
    var parity_packets: usize = 0;
    var block_start: usize = 0;
    while (block_start < packet_count) : (block_start += fec_block) {
        const block_end = @min(block_start + fec_block, packet_count);
        var block_losses: usize = 0;
        for (block_start..block_end) |index| {
            if (lost[index]) block_losses += 1;
        }
        if (block_end - block_start == fec_block) {
            parity_packets += 1;
            if (block_losses == 1) recovered_by_fec += 1;
        }
    }

    const fec = Outcome{
        .dropped = dropped,
        .residual = dropped - recovered_by_fec,
        .overhead_packets = parity_packets,
        .latency_ms = 0,
    };

    const label = switch (pattern) {
        .uniform => "uniform 5%",
        .burst => "burst 5x1%",
    };
    try ctx.stdout.print("{s}: dropped {d}\n", .{ label, dropped });
    try printOutcome(ctx, "none", no_recovery);
    try printOutcome(ctx, "nack", nack);
    try printOutcome(ctx, "fec ", fec);
    try ctx.stdout.writeByte('\n');
}

fn printOutcome(ctx: Context, label: []const u8, outcome: Outcome) !void {
    const residual_percent = @as(f64, @floatFromInt(outcome.residual)) /
        @as(f64, @floatFromInt(packet_count)) * 100;
    const overhead_percent = @as(f64, @floatFromInt(outcome.overhead_packets)) /
        @as(f64, @floatFromInt(packet_count)) * 100;

    try ctx.stdout.print(
        "  {s}: residual {d} ({d:.1}%), overhead {d} packets ({d:.1}%), latency +{d} ms\n",
        .{
            label,
            outcome.residual,
            residual_percent,
            outcome.overhead_packets,
            overhead_percent,
            outcome.latency_ms,
        },
    );
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Compare no recovery, NACK retransmission and XOR FEC under uniform
        \\and bursty loss.
        \\
        \\Usage:
        \\  rtc-zig run ch08/03_recovery
        \\
    );
}
