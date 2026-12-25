//! Real UDP link: STUN binding, RTP media and a receiver report.
//!
//! The other TOC ch7 project lessons build and parse packets in memory. This one
//! sends them through actual loopback datagram sockets, in the same order a
//! WebRTC peer uses on an established candidate pair:
//!
//!   client --STUN Binding Request (MESSAGE-INTEGRITY + FINGERPRINT)--> server
//!   client <--STUN Binding Success (XOR-MAPPED-ADDRESS)--------------- server
//!   client <--RTP audio packets (one lost, one reordered)------------- server
//!   client --RTCP Receiver Report (fraction lost)--------------------> server
//!
//! Every step checks a property that an in-memory test cannot: datagram
//! boundaries, the source address observed by the server, and the fact that
//! the XOR-MAPPED-ADDRESS really is the client's bound UDP port.
//!
//!   rtc-zig run ch07/10_udp_link
//!   rtc-zig run ch07/10_udp_link -- --host 127.0.0.1 --port 0 --packets 10

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const stun = @import("../../rtc/stun.zig");
const rtp = @import("../../rtc/rtp.zig");
const rtcp = @import("../../rtc/rtcp.zig");

const shared_key = "rtc-zig-udp-link";
const media_ssrc: u32 = 0x1234_5678;
const reporter_ssrc: u32 = 0x8765_4321;
/// Payload type for a dynamic Opus stream.
const opus_payload_type: u8 = 111;
/// 20 ms at 48 kHz.
const timestamp_step: u32 = 960;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(argv, "--host") orelse "127.0.0.1";
    const port = try args.u16Value(argv, "--port", 0);
    const requested = try args.u64Value(argv, "--packets", 10);
    // The packet count drives a fixed loss/reorder pattern, so keep it small.
    const total: u16 = @intCast(std.math.clamp(requested, 1, 250));

    var server = try net.bindUdp(ctx.io, host, port);
    defer server.close(ctx.io);
    var client = try net.bindUdp(ctx.io, host, 0);
    defer client.close(ctx.io);

    const server_port = server.address.getPort();
    const client_port = client.address.getPort();

    try ctx.stdout.print(
        "link   : UDP {s}:{d} (server) <-> {s}:{d} (client)\n",
        .{ host, server_port, host, client_port },
    );

    const mapped_port = try stunExchange(ctx, &client, &server, host, server_port);
    if (mapped_port) |observed| {
        try ctx.stdout.print(
            "link   : server saw client port {d}, XOR-MAPPED-ADDRESS reports {d} ({s})\n",
            .{ client_port, observed, if (observed == client_port) "match" else "MISMATCH" },
        );
    }

    try mediaExchange(ctx, &client, &server, host, server_port, client_port, total);
}

/// Runs the Binding Request/Response exchange. Returns the port carried in the
/// server's XOR-MAPPED-ADDRESS, or null when a datagram never arrived.
fn stunExchange(
    ctx: Context,
    client: *const net.Socket,
    server: *const net.Socket,
    host: []const u8,
    server_port: u16,
) !?u16 {
    const transaction_id = [12]u8{
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55,
        0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb,
    };
    const request_attributes = [_]stun.AttributeInput{
        .{ .kind = stun.attribute_kind.username, .value = "alice" },
        .{ .kind = stun.attribute_kind.software, .value = "rtc-zig client" },
    };
    const request = try stun.buildWithOptions(
        ctx.gpa,
        stun.method.binding,
        .request,
        transaction_id,
        &request_attributes,
        .{ .integrity_key = shared_key, .fingerprint = true },
    );
    defer ctx.gpa.free(request);

    try net.sendDatagram(ctx.io, client, host, server_port, request);
    try ctx.stdout.print("\nSTUN   : request  {d} B -> server\n", .{request.len});

    var buffer: [1500]u8 = undefined;
    const incoming = try net.receiveDatagram(ctx.io, server, &buffer);

    var parsed = try stun.parse(ctx.gpa, incoming.data);
    defer parsed.deinit(ctx.gpa);

    try ctx.stdout.writeAll("STUN   : server   integrity=");
    try ctx.stdout.writeAll(yesNo(stun.verifyIntegrity(incoming.data, shared_key)));
    try ctx.stdout.writeAll(" fingerprint=");
    try ctx.stdout.writeAll(yesNo(stun.verifyFingerprint(incoming.data)));
    try ctx.stdout.print(" class={s} attrs={d} txid=", .{
        @tagName(parsed.class),
        parsed.attributes.len,
    });
    for (parsed.transaction_id) |byte| try ctx.stdout.print("{x:0>2}", .{byte});
    try ctx.stdout.writeByte('\n');

    // The response echoes the transaction id and reflects the source address
    // of the request, which is what a real STUN server does.
    var value_buffer: [20]u8 = undefined;
    const mapped = toStunAddress(incoming.from);
    const mapped_value = stun.writeAddressValue(
        mapped,
        parsed.transaction_id,
        true,
        &value_buffer,
    );
    const response_attributes = [_]stun.AttributeInput{
        .{ .kind = stun.attribute_kind.xor_mapped_address, .value = mapped_value },
        .{ .kind = stun.attribute_kind.software, .value = "rtc-zig server" },
    };
    const response = try stun.buildWithOptions(
        ctx.gpa,
        stun.method.binding,
        .success_response,
        parsed.transaction_id,
        &response_attributes,
        .{ .integrity_key = shared_key, .fingerprint = true },
    );
    defer ctx.gpa.free(response);

    try net.sendDatagramTo(ctx.io, server, &incoming.from, response);
    try ctx.stdout.print("STUN   : response {d} B -> client\n", .{response.len});

    const reply = try net.receiveDatagram(ctx.io, client, &buffer);
    var reply_parsed = try stun.parse(ctx.gpa, reply.data);
    defer reply_parsed.deinit(ctx.gpa);

    const reply_ok = stun.verifyIntegrity(reply.data, shared_key) and
        stun.verifyFingerprint(reply.data);
    const address_value = reply_parsed.attribute(stun.attribute_kind.xor_mapped_address) orelse {
        try ctx.stdout.writeAll("STUN   : reply has no XOR-MAPPED-ADDRESS\n");
        return null;
    };
    const observed = try stun.parseAddress(
        address_value,
        reply_parsed.transaction_id,
        true,
    );

    try ctx.stdout.writeAll("STUN   : client   verified=");
    try ctx.stdout.writeAll(yesNo(reply_ok));
    try ctx.stdout.writeAll(" observed=");
    try printStunAddress(ctx.stdout, observed);
    try ctx.stdout.writeByte('\n');

    return observed.port;
}

/// Sends RTP from the server socket and receives it on the client socket. One
/// sequence number is skipped (loss) and another is sent after the end
/// (reordering), so the receiver's counters have something to report.
fn mediaExchange(
    ctx: Context,
    client: *const net.Socket,
    server: *const net.Socket,
    host: []const u8,
    server_port: u16,
    client_port: u16,
    total: u16,
) !void {
    const has_gap = total >= 6;
    const lost_sequence: u16 = if (has_gap) 3 else 0;
    const late_sequence: u16 = if (has_gap) 5 else 0;

    var sent: usize = 0;
    var sequence: u16 = 1;
    while (sequence <= total) : (sequence += 1) {
        if (sequence == lost_sequence or sequence == late_sequence) continue;
        try sendRtp(ctx, server, host, client_port, sequence, total);
        sent += 1;
    }
    if (has_gap) {
        try sendRtp(ctx, server, host, client_port, late_sequence, total);
        sent += 1;
    }

    if (has_gap) {
        try ctx.stdout.print(
            "\nRTP    : server sent {d}/{d} packets (drop seq {d}, delay seq {d})\n",
            .{ sent, total, lost_sequence, late_sequence },
        );
    } else {
        try ctx.stdout.print("\nRTP    : server sent {d}/{d} packets\n", .{ sent, total });
    }

    var stats: ReceiverStats = .{};
    var buffer: [1500]u8 = undefined;
    while (stats.received < sent) {
        const incoming = try net.receiveDatagram(ctx.io, client, &buffer);
        var packet = try rtp.parse(ctx.gpa, incoming.data);
        defer packet.deinit(ctx.gpa);
        stats.observe(packet.sequence);
    }

    const fraction = stats.fractionLost();
    try ctx.stdout.print(
        "RTP    : client received {d} datagrams (sent {d}), expected {d}, lost {d}, reordered {d}, fraction {d}/256\n",
        .{ stats.received, sent, stats.expected(), stats.lost(), stats.reordered, fraction },
    );

    const report = rtcp.ReportBlock{
        .ssrc = media_ssrc,
        .fraction_lost = fraction,
        .cumulative_lost = stats.lost(),
        .extended_highest_sequence = stats.highest,
        .jitter = 0,
        .last_sender_report = 0,
        .delay_since_last_sender_report = 0,
    };
    const receiver_report = try rtcp.buildReceiverReport(ctx.gpa, .{
        .reporter_ssrc = reporter_ssrc,
        .reports = &.{report},
    });
    defer ctx.gpa.free(receiver_report);

    try net.sendDatagram(ctx.io, client, host, server_port, receiver_report);
    try ctx.stdout.print("RTCP   : client sent RR {d} B -> server\n", .{receiver_report.len});

    const incoming = try net.receiveDatagram(ctx.io, server, &buffer);
    const packets = try rtcp.parseCompound(ctx.gpa, incoming.data);
    defer rtcp.deinitPackets(ctx.gpa, packets);

    for (packets) |packet| {
        if (packet.payload_type != rtcp.packet_type.receiver_report) continue;
        const block = rtcp.reportBlock(packet, 0) orelse continue;
        try ctx.stdout.print(
            "RTCP   : server   parsed RR: media ssrc=0x{x} fraction={d}/256 lost={d} highest={d}\n",
            .{ block.ssrc, block.fraction_lost, block.cumulative_lost, block.extended_highest_sequence },
        );
    }
}

fn sendRtp(
    ctx: Context,
    socket: *const net.Socket,
    host: []const u8,
    port: u16,
    sequence: u16,
    total: u16,
) !void {
    var payload: [160]u8 = undefined;
    for (&payload, 0..) |*byte, index| {
        byte.* = @truncate(@as(u32, sequence) *% 31 +% @as(u32, @intCast(index)));
    }

    const header = rtp.Header{
        .marker = sequence == total,
        .payload_type = opus_payload_type,
        .sequence = sequence,
        .timestamp = @as(u32, sequence - 1) * timestamp_step,
        .ssrc = media_ssrc,
    };
    const packet = try rtp.build(ctx.gpa, header, &payload);
    defer ctx.gpa.free(packet);
    try net.sendDatagram(ctx.io, socket, host, port, packet);
}

/// Sequence-number accounting with the same quantities an RTCP report block
/// needs. No wrap handling: the lesson never reaches 65535 packets.
const ReceiverStats = struct {
    first: ?u16 = null,
    highest: u16 = 0,
    received: u32 = 0,
    reordered: u32 = 0,

    fn observe(self: *ReceiverStats, sequence: u16) void {
        if (self.first) |first| {
            if (sequence > self.highest) {
                self.highest = sequence;
            } else if (sequence < first or sequence < self.highest) {
                self.reordered += 1;
            }
        } else {
            self.first = sequence;
            self.highest = sequence;
        }
        self.received += 1;
    }

    fn expected(self: *const ReceiverStats) u32 {
        const first = self.first orelse return 0;
        return @as(u32, self.highest) - first + 1;
    }

    fn lost(self: *const ReceiverStats) i32 {
        return @as(i32, @intCast(self.expected())) - @as(i32, @intCast(self.received));
    }

    /// RFC 3550: lost/expected scaled by 256, saturated to one byte.
    fn fractionLost(self: *const ReceiverStats) u8 {
        const expected_count = self.expected();
        if (expected_count == 0) return 0;
        const missing = self.lost();
        if (missing <= 0) return 0;
        const scaled = @divTrunc(@as(i64, missing) * 256, @as(i64, expected_count));
        return @intCast(@min(scaled, 255));
    }
};

fn toStunAddress(address: net.IpAddress) stun.SocketAddress {
    var out = stun.SocketAddress{
        .family = .ipv4,
        .port = address.getPort(),
        .address = @splat(0),
    };
    switch (address) {
        .ip4 => |ip| {
            out.family = .ipv4;
            out.address[0..4].* = ip.bytes;
        },
        .ip6 => |ip| {
            out.family = .ipv6;
            out.address = ip.bytes;
        },
    }
    return out;
}

fn printStunAddress(writer: *std.Io.Writer, address: stun.SocketAddress) !void {
    switch (address.family) {
        .ipv4 => try writer.print("{d}.{d}.{d}.{d}:{d}", .{
            address.address[0],
            address.address[1],
            address.address[2],
            address.address[3],
            address.port,
        }),
        .ipv6 => {
            try writer.writeByte('[');
            var index: usize = 0;
            while (index < 8) : (index += 1) {
                if (index > 0) try writer.writeByte(':');
                const group = (@as(u16, address.address[index * 2]) << 8) |
                    @as(u16, address.address[index * 2 + 1]);
                try writer.print("{x}", .{group});
            }
            try writer.print("]:{d}", .{address.port});
        },
    }
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

test "receiver stats count loss and reordering" {
    var stats: ReceiverStats = .{};
    try std.testing.expectEqual(@as(u32, 0), stats.expected());

    // 1, 2, 4, 5, 3: one gap (3) and one late packet.
    for ([_]u16{ 1, 2, 4, 5, 3 }) |sequence| stats.observe(sequence);

    try std.testing.expectEqual(@as(u32, 5), stats.received);
    try std.testing.expectEqual(@as(u32, 5), stats.expected());
    try std.testing.expectEqual(@as(i32, 0), stats.lost());
    try std.testing.expectEqual(@as(u32, 1), stats.reordered);
    try std.testing.expectEqual(@as(u8, 0), stats.fractionLost());

    // A missing 3 leaves expected at 5 and received at 4.
    var lossy: ReceiverStats = .{};
    for ([_]u16{ 1, 2, 4, 5 }) |sequence| lossy.observe(sequence);
    try std.testing.expectEqual(@as(i32, 1), lossy.lost());
    try std.testing.expectEqual(@as(u8, 51), lossy.fractionLost()); // 256/5
}

test "net addresses convert to STUN socket addresses" {
    const ip4 = try net.parseAddress("192.0.2.10", 5000);
    const v4 = toStunAddress(ip4);
    try std.testing.expectEqual(stun.Family.ipv4, v4.family);
    try std.testing.expectEqual(@as(u16, 5000), v4.port);
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 10 }, v4.address[0..4]);

    const ip6 = try net.parseAddress("2001:db8::1", 6000);
    const v6 = toStunAddress(ip6);
    try std.testing.expectEqual(stun.Family.ipv6, v6.family);
    try std.testing.expectEqual(@as(u16, 6000), v6.port);
    try std.testing.expectEqual(@as(u8, 0x20), v6.address[0]);
    try std.testing.expectEqual(@as(u8, 0x01), v6.address[15]);
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Exercise STUN, RTP and RTCP over real loopback UDP sockets.
        \\
        \\Usage:
        \\  rtc-zig run ch07/10_udp_link [options]
        \\
        \\Options:
        \\  --host <ip>      Bind address for both sockets (default 127.0.0.1)
        \\  --port <n>       Server port, 0 picks an ephemeral one (default 0)
        \\  --packets <n>    RTP packets to send, 1-250 (default 10)
        \\
    );
}
