//! SCTP association and DataChannel setup (book ch07 / 7.4).
//!
//! Runs a local association: INIT/INIT-ACK, cookie exchange, DCEP open/ack,
//! ordered messages, a simulated loss with a gap SACK and retransmission, then
//! shutdown. Packets are real SCTP over DTLS payloads with CRC-32c; only the
//! transport below them is simulated.
//!
//!   rtc-zig run ch07/09_sctp

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const sctp = @import("../../rtc/sctp.zig");
const hex = @import("../../common/hex.zig");

const client_tag: u32 = 0xA1A1_A1A1;
const server_tag: u32 = 0xB2B2_B2B2;
const client_tsn: u32 = 1000;
const server_tsn: u32 = 2000;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;
    // --- Handshake --------------------------------------------------------
    const extensions = [_]u8{ 0, 1, 2, 3, 7, 8, 10, 11, 14, 192 };
    const parameters = [_]sctp.ParameterInput{
        .{ .kind = sctp.parameter_type.supported_extensions, .value = &extensions },
        .{ .kind = sctp.parameter_type.forward_tsn_supported, .value = &.{} },
    };

    const init_chunk = try sctp.buildInitChunk(gpa, sctp.chunk_type.init, client_tag, 131072, 16, 16, client_tsn, &parameters);
    defer gpa.free(init_chunk);
    const init_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, 0, &.{init_chunk});
    defer gpa.free(init_packet);

    const init_ack_chunk = try sctp.buildInitChunk(gpa, sctp.chunk_type.init_ack, server_tag, 131072, 16, 16, server_tsn, &parameters);
    defer gpa.free(init_ack_chunk);
    const init_ack_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, client_tag, &.{init_ack_chunk});
    defer gpa.free(init_ack_packet);

    try printInit(ctx, "INIT      ", init_packet);
    try printInit(ctx, "INIT ACK  ", init_ack_packet);

    var cookie: [34]u8 = undefined;
    ctx.io.random(&cookie);
    const cookie_chunk = try sctp.buildCookieEcho(gpa, &cookie);
    defer gpa.free(cookie_chunk);
    const cookie_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, server_tag, &.{cookie_chunk});
    defer gpa.free(cookie_packet);
    const cookie_ack_chunk = try sctp.buildCookieAck(gpa);
    defer gpa.free(cookie_ack_chunk);
    const cookie_ack_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, client_tag, &.{cookie_ack_chunk});
    defer gpa.free(cookie_ack_packet);

    try ctx.stdout.print("COOKIE ECHO: packet {d} B, cookie {d} B\n", .{ cookie_packet.len, cookie.len });
    try ctx.stdout.print("COOKIE ACK : packet {d} B\n", .{cookie_ack_packet.len});

    // --- Association state ------------------------------------------------
    var sender_client = sctp.Sender.init(gpa, client_tsn);
    defer sender_client.deinit();
    var receiver_server = sctp.Receiver.init(gpa, client_tsn);
    defer receiver_server.deinit();
    var sender_server = sctp.Sender.init(gpa, server_tsn);
    defer sender_server.deinit();
    var receiver_client = sctp.Receiver.init(gpa, server_tsn);
    defer receiver_client.deinit();

    var messages: std.ArrayList(sctp.Message) = .empty;
    defer messages.deinit(gpa);

    // --- DCEP open from the client ---------------------------------------
    const open = try sctp.dcep.buildOpen(gpa, sctp.dcep.channel_type.reliable, 0, 0, "chat", "webrtc");
    defer gpa.free(open);
    const open_chunks = try sender_client.send(0, true, sctp.ppid.dcep, open, 1000);
    defer gpa.free(open_chunks);
    const open_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, server_tag, &.{open_chunks});
    defer gpa.free(open_packet);

    try ctx.stdout.print("\nDATA      : TSN {d}, PPID {d}, {d} B payload (DATA_CHANNEL_OPEN)\n", .{
        client_tsn,
        sctp.ppid.dcep,
        open.len,
    });
    try deliverPacket(ctx, &receiver_server, gpa, open_packet, &messages);

    // --- DCEP ack from the server ----------------------------------------
    const ack = try sctp.dcep.buildAck(gpa);
    defer gpa.free(ack);
    const ack_chunks = try sender_server.send(0, true, sctp.ppid.dcep, ack, 1000);
    defer gpa.free(ack_chunks);
    const ack_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, client_tag, &.{ack_chunks});
    defer gpa.free(ack_packet);
    try deliverPacket(ctx, &receiver_client, gpa, ack_packet, &messages);

    // --- Ordered data -----------------------------------------------------
    const hello_chunks = try sender_client.send(0, false, sctp.ppid.webrtc_string, "hello sctp", 1000);
    defer gpa.free(hello_chunks);
    const hello_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, server_tag, &.{hello_chunks});
    defer gpa.free(hello_packet);
    try deliverPacket(ctx, &receiver_server, gpa, hello_packet, &messages);

    // --- Simulated loss of one DATA chunk --------------------------------
    const one_chunks = try sender_client.send(0, false, sctp.ppid.webrtc_string, "one", 1000);
    defer gpa.free(one_chunks);
    const two_chunks = try sender_client.send(0, false, sctp.ppid.webrtc_string, "two", 1000);
    defer gpa.free(two_chunks);

    const two_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, server_tag, &.{two_chunks});
    defer gpa.free(two_packet);
    try ctx.stdout.print("\nSimulated loss: TSN {d} dropped, TSN {d} still arrives\n", .{
        client_tsn + 2,
        client_tsn + 3,
    });
    try deliverPacket(ctx, &receiver_server, gpa, two_packet, &messages);

    const gap_sack_chunk = try receiver_server.buildSack(131072);
    defer gpa.free(gap_sack_chunk);
    const gap_sack_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, client_tag, &.{gap_sack_chunk});
    defer gpa.free(gap_sack_packet);

    var gap_packet_parsed = try sctp.parsePacket(gpa, gap_sack_packet);
    defer gap_packet_parsed.deinit(gpa);
    var gap_sack = try sctp.parseSack(gpa, gap_packet_parsed.chunks[0]);
    defer gap_sack.deinit(gpa);

    try ctx.stdout.print("SACK      : cumulative {d}, gaps {d}, {d} B\n", .{
        gap_sack.cumulative_tsn,
        gap_sack.gaps.len,
        gap_sack_packet.len,
    });
    for (gap_sack.gaps) |gap| {
        try ctx.stdout.print("  gap ack {d}..{d} (relative to cumulative)\n", .{ gap.start, gap.end });
    }

    const removed = sender_client.acknowledge(gap_sack);
    try ctx.stdout.print("acknowledged {d} chunks, {d} still in flight\n", .{
        removed,
        sender_client.inflight.items.len,
    });

    const retransmit = try sender_client.retransmit();
    defer gpa.free(retransmit);
    const retransmit_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, server_tag, &.{retransmit});
    defer gpa.free(retransmit_packet);
    try ctx.stdout.print("retransmit: {d} B\n", .{retransmit_packet.len});
    try deliverPacket(ctx, &receiver_server, gpa, retransmit_packet, &messages);

    const final_sack_chunk = try receiver_server.buildSack(131072);
    defer gpa.free(final_sack_chunk);
    const final_sack_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, client_tag, &.{final_sack_chunk});
    defer gpa.free(final_sack_packet);
    var final_packet_parsed = try sctp.parsePacket(gpa, final_sack_packet);
    defer final_packet_parsed.deinit(gpa);
    var final_sack = try sctp.parseSack(gpa, final_packet_parsed.chunks[0]);
    defer final_sack.deinit(gpa);
    try ctx.stdout.print("SACK      : cumulative {d}, gaps {d}\n", .{
        final_sack.cumulative_tsn,
        final_sack.gaps.len,
    });

    // --- Shutdown ---------------------------------------------------------
    const shutdown_chunk = try sctp.buildShutdown(gpa, receiver_server.cumulativeTsn());
    defer gpa.free(shutdown_chunk);
    const shutdown_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, server_tag, &.{shutdown_chunk});
    defer gpa.free(shutdown_packet);
    const shutdown_ack_chunk = try sctp.buildShutdownAck(gpa);
    defer gpa.free(shutdown_ack_chunk);
    const shutdown_ack_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, client_tag, &.{shutdown_ack_chunk});
    defer gpa.free(shutdown_ack_packet);
    const complete_chunk = try sctp.buildShutdownComplete(gpa);
    defer gpa.free(complete_chunk);
    const complete_packet = try sctp.buildPacket(gpa, sctp.webrtc_port, sctp.webrtc_port, server_tag, &.{complete_chunk});
    defer gpa.free(complete_packet);

    try ctx.stdout.print("\nSHUTDOWN  : {d} B, SHUTDOWN ACK {d} B, SHUTDOWN COMPLETE {d} B\n", .{
        shutdown_packet.len,
        shutdown_ack_packet.len,
        complete_packet.len,
    });

    try ctx.stdout.writeAll("\nDATA packet hex (first message):\n");
    try hex.write(ctx.stdout, open_packet, .{ .style = .xxd, .width = 16 });
    try ctx.stdout.writeAll("Gap SACK packet hex:\n");
    try hex.write(ctx.stdout, gap_sack_packet, .{ .style = .xxd, .width = 16 });
}

fn printInit(ctx: Context, label: []const u8, packet_bytes: []const u8) !void {
    var packet = try sctp.parsePacket(ctx.gpa, packet_bytes);
    defer packet.deinit(ctx.gpa);
    var init = try sctp.parseInit(ctx.gpa, packet.chunks[0]);
    defer init.deinit(ctx.gpa);

    try ctx.stdout.print("{s}: packet {d} B, tag 0x{x:0>8}, streams {d}/{d}, TSN {d}, params {d}\n", .{
        label,
        packet_bytes.len,
        init.initiate_tag,
        init.outbound_streams,
        init.inbound_streams,
        init.initial_tsn,
        init.parameters.len,
    });
}

fn deliverPacket(
    ctx: Context,
    receiver: *sctp.Receiver,
    gpa: std.mem.Allocator,
    packet_bytes: []const u8,
    messages: *std.ArrayList(sctp.Message),
) !void {
    var packet = try sctp.parsePacket(gpa, packet_bytes);
    defer packet.deinit(gpa);

    for (packet.chunks) |chunk| try receiver.receive(chunk, messages);

    defer {
        for (messages.items) |*message| message.deinit(gpa);
        messages.clearRetainingCapacity();
    }
    for (messages.items) |message| {
        try ctx.stdout.print("  delivered: stream {d} seq {d} ppid {d} ", .{
            message.stream_id,
            message.stream_sequence,
            message.ppid,
        });
        if (message.ppid == sctp.ppid.dcep) {
            if (sctp.dcep.parseOpen(message.payload)) |open| {
                try ctx.stdout.print("DATA_CHANNEL_OPEN label=\"{s}\" protocol=\"{s}\"", .{
                    open.label,
                    open.protocol,
                });
            } else if (message.payload.len == 1 and message.payload[0] == sctp.dcep.ack_message) {
                try ctx.stdout.writeAll("DATA_CHANNEL_ACK");
            } else {
                try ctx.stdout.writeAll("DCEP");
            }
        } else {
            try ctx.stdout.print("\"{s}\"", .{message.payload});
        }
        try ctx.stdout.writeByte('\n');
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run an SCTP association: handshake, DCEP, ordered data, a gap
        \\SACK with retransmission, and shutdown.
        \\
        \\Usage:
        \\  rtc-zig run ch07/09_sctp
        \\
    );
}
