//! Real multi-node loopback: three UDP clients, one SFU-style relay.
//!
//! `ch09/02_topology` models the bandwidth of mesh/SFU/MCU with arithmetic.
//! This lesson actually moves datagrams on 127.0.0.1:
//!
//!   c0 --\
//!   c1 ---> relay ---> every client except the sender
//!   c2 --/
//!
//! Each round every client sends one RTP packet to the relay, the relay
//! forwards it to the other two clients, and each client measures the delay by
//! SSRC/sequence. One forward is dropped on purpose in the middle round so the
//! loss accounting has something to find. Because the schedule is synchronous,
//! every socket knows exactly how many datagrams to expect and no timeout is
//! needed (Zig 0.17 has no portable timed receive on Windows).
//!
//!   rtc-zig run ch09/03_loopback
//!   rtc-zig run ch09/03_loopback -- --rounds 50 --payload 320
//!
//! Output is ASCII only: packet counts, loss, relay bytes and delay
//! min/avg/p95/max in milliseconds.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const time = @import("../../common/time.zig");
const rtp = @import("../../rtc/rtp.zig");

const clients = 3;
const ssrc_base: u32 = 0x1000;
const max_rounds: usize = 1000;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(argv, "--host") orelse "127.0.0.1";
    const requested_rounds = try args.u32Value(argv, "--rounds", 20);
    const clamped_rounds = @min(@max(requested_rounds, 1), @as(u32, max_rounds));
    const rounds: usize = clamped_rounds;
    const payload_size: usize = try args.u32Value(argv, "--payload", 160);

    // --- Sockets ----------------------------------------------------------
    var relay = try net.bindUdp(ctx.io, host, 0);
    defer relay.close(ctx.io);
    const relay_port = relay.address.getPort();

    var sockets: [clients]net.Socket = undefined;
    var bound: usize = 0;
    defer {
        for (sockets[0..bound]) |*socket| socket.close(ctx.io);
    }
    for (&sockets) |*socket| {
        socket.* = try net.bindUdp(ctx.io, host, 0);
        bound += 1;
    }

    try ctx.stdout.print(
        "relay  : UDP {s}:{d}, forwards to all but the sender\n",
        .{ host, relay_port },
    );
    try ctx.stdout.print("clients: ", .{});
    for (&sockets, 0..) |*socket, index| {
        if (index != 0) try ctx.stdout.writeAll(", ");
        try ctx.stdout.print("c{d} {s}:{d}", .{ index, host, socket.address.getPort() });
    }
    try ctx.stdout.print("\nrounds : {d}, payload {d} B, RTP + header = {d} B\n\n", .{
        rounds,
        payload_size,
        12 + payload_size,
    });

    const payload_buffer = try ctx.gpa.alloc(u8, payload_size);
    defer ctx.gpa.free(payload_buffer);
    @memset(payload_buffer, 'x');

    // send_ns[round][sender]
    const send_ns = try ctx.gpa.alloc([clients]i64, rounds);
    defer ctx.gpa.free(send_ns);

    // Delays are collected per (receiver, sender) pair and sorted for p95.
    const delays = try ctx.gpa.alloc(i64, clients * clients * rounds);
    defer ctx.gpa.free(delays);
    var delay_counts: [clients * clients]usize = @splat(0);
    var stats: [clients][clients]Stats = undefined;
    for (&stats) |*row| {
        for (row) |*entry| entry.* = .{};
    }

    var relay_ingress_packets: usize = 0;
    var relay_ingress_bytes: usize = 0;
    var relay_egress_packets: usize = 0;
    var relay_egress_bytes: usize = 0;
    var dropped: usize = 0;
    const drop_round = if (rounds >= 2) rounds / 2 else std.math.maxInt(usize);

    var buffer: [2048]u8 = undefined;

    var round: usize = 0;
    while (round < rounds) : (round += 1) {
        // 1. Every client sends one packet to the relay.
        for (0..clients) |sender| {
            const packet = try rtp.build(ctx.gpa, .{
                .payload_type = 111,
                .sequence = @intCast(round),
                .timestamp = @intCast(round * 960),
                .ssrc = ssrc_base + @as(u32, @intCast(sender)),
            }, payload_buffer);
            defer ctx.gpa.free(packet);

            send_ns[round][sender] = monotonicNanoseconds(ctx.io);
            try net.sendDatagram(ctx.io, &sockets[sender], host, relay_port, packet);
        }

        // 2. The relay drains exactly `clients` datagrams and fans them out.
        for (0..clients) |_| {
            const incoming = try net.receiveDatagram(ctx.io, &relay, &buffer);
            relay_ingress_packets += 1;
            relay_ingress_bytes += incoming.data.len;

            var header = try rtp.parse(ctx.gpa, incoming.data);
            defer header.deinit(ctx.gpa);
            const sender = senderIndex(header.ssrc) orelse return error.InvalidSsrc;

            for (0..clients) |receiver| {
                if (receiver == sender) continue;
                if (round == drop_round and sender == 0 and receiver == 1) {
                    dropped += 1;
                    continue;
                }
                try net.sendDatagram(
                    ctx.io,
                    &relay,
                    host,
                    sockets[receiver].address.getPort(),
                    incoming.data,
                );
                relay_egress_packets += 1;
                relay_egress_bytes += incoming.data.len;
            }
        }

        // 3. Each client receives the forwards addressed to it.
        for (0..clients) |receiver| {
            var expected: usize = 0;
            for (0..clients) |sender| {
                if (sender == receiver) continue;
                if (round == drop_round and sender == 0 and receiver == 1) continue;
                expected += 1;
            }

            for (0..expected) |_| {
                const incoming = try net.receiveDatagram(ctx.io, &sockets[receiver], &buffer);
                var header = try rtp.parse(ctx.gpa, incoming.data);
                defer header.deinit(ctx.gpa);
                const sender = senderIndex(header.ssrc) orelse return error.InvalidSsrc;

                const pair = receiver * clients + sender;
                const delay = monotonicNanoseconds(ctx.io) - send_ns[round][sender];
                delays[pair * rounds + delay_counts[pair]] = delay;
                delay_counts[pair] += 1;

                stats[receiver][sender].observe(header.sequence, header.payload.len == payload_size);
            }
        }
    }

    // --- Report -----------------------------------------------------------
    try ctx.stdout.writeAll(
        "recv   lost  bad   delay min/avg/p95/max (ms)\n" ++
            " c0 <- c1, c2 ...\n",
    );
    for (0..clients) |receiver| {
        for (0..clients) |sender| {
            if (sender == receiver) continue;
            const pair = receiver * clients + sender;
            const count = delay_counts[pair];
            const values = delays[pair * rounds ..][0..count];
            std.sort.pdq(i64, values, {}, std.sort.asc(i64));

            const entry = stats[receiver][sender];
            try ctx.stdout.print(
                "c{d} <- c{d}  {d:>3}  {d:>3}  {d:>3}   ",
                .{ receiver, sender, entry.received, entry.lost, entry.corrupt },
            );
            if (count == 0) {
                try ctx.stdout.writeAll("-\n");
                continue;
            }
            const p95 = values[@min((count * 95) / 100, count - 1)];
            var sum_ns: i64 = 0;
            for (values) |value| sum_ns += value;
            try ctx.stdout.print("{d:.3}/{d:.3}/{d:.3}/{d:.3}\n", .{
                nsToMs(values[0]),
                nsToMs(@divTrunc(sum_ns, @as(i64, @intCast(count)))),
                nsToMs(p95),
                nsToMs(values[count - 1]),
            });
        }
    }

    const fanout = if (relay_ingress_packets == 0)
        0.0
    else
        @as(f64, @floatFromInt(relay_egress_packets)) /
            @as(f64, @floatFromInt(relay_ingress_packets));

    try ctx.stdout.print(
        "\nrelay  : in {d} pkt / {d} B, out {d} pkt / {d} B, fan-out {d:.2}x, dropped {d}\n",
        .{
            relay_ingress_packets,
            relay_ingress_bytes,
            relay_egress_packets,
            relay_egress_bytes,
            fanout,
            dropped,
        },
    );
    try ctx.stdout.print(
        "model  : N={d} means each packet is forwarded {d} times; fan-out {d:.2}x + {d} dropped = {d:.2}x\n",
        .{
            clients,
            clients - 1,
            fanout,
            dropped,
            @as(f64, @floatFromInt(relay_egress_packets + dropped)) /
                @as(f64, @floatFromInt(relay_ingress_packets)),
        },
    );
    if (dropped == 0) {
        try ctx.stdout.print(
            "loss   : no deliberate drop; clients report {d} missing\n",
            .{totalLost(&stats)},
        );
    } else {
        try ctx.stdout.print(
            "loss   : {d} forwarded packet(s) dropped in round {d}; clients report {d} missing\n",
            .{ dropped, drop_round, totalLost(&stats) },
        );
    }
}

fn senderIndex(ssrc: u32) ?usize {
    if (ssrc < ssrc_base or ssrc >= ssrc_base + clients) return null;
    return @intCast(ssrc - ssrc_base);
}

/// `Timestamp.nanoseconds` is an i96; process lifetimes fit in i64 easily.
fn monotonicNanoseconds(io: std.Io) i64 {
    return @intCast(time.monotonic(io).raw.nanoseconds);
}

fn nsToMs(nanoseconds: i64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1_000_000.0;
}

const Stats = struct {
    received: usize = 0,
    lost: usize = 0,
    corrupt: usize = 0,
    last_sequence: ?u16 = null,

    /// Records one accepted packet. Sequence numbers increase by one per round
    /// in this lesson, so any gap is a lost forward.
    fn observe(self: *Stats, sequence: u16, payload_intact: bool) void {
        if (self.last_sequence) |last| {
            if (sequence > last + 1) self.lost += sequence - last - 1;
        }
        self.last_sequence = sequence;
        self.received += 1;
        if (!payload_intact) self.corrupt += 1;
    }
};

fn totalLost(stats: *const [clients][clients]Stats) usize {
    var total: usize = 0;
    for (stats) |row| {
        for (row) |entry| total += entry.lost;
    }
    return total;
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run three UDP clients through one SFU-style relay on loopback and
        \\measure fan-out, loss and per-pair delay.
        \\
        \\Usage:
        \\  rtc-zig run ch09/03_loopback [options]
        \\
        \\Options:
        \\  --host <ip>      Bind address for all sockets (default 127.0.0.1)
        \\  --rounds <n>     Rounds to run, 1..1000 (default 20)
        \\  --payload <n>    RTP payload bytes per packet (default 160)
        \\
    );
}

test "sequence gaps become lost packets" {
    var stats: Stats = .{};
    stats.observe(0, true);
    stats.observe(1, true);
    stats.observe(4, true);
    try std.testing.expectEqual(@as(usize, 3), stats.received);
    try std.testing.expectEqual(@as(usize, 2), stats.lost);

    // A duplicate or reordered packet does not create a negative gap.
    stats.observe(4, true);
    try std.testing.expectEqual(@as(usize, 2), stats.lost);

    stats.observe(5, false);
    try std.testing.expectEqual(@as(usize, 1), stats.corrupt);
}
