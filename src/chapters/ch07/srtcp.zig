//! SRTCP over a real UDP socket, plus the replay window and ROC estimator.
//!
//! RTCP carries control information (sender reports, feedback), so it is
//! protected with its own keys: labels 0x03/0x04/0x05 of the same master key
//! used for SRTP. This lesson:
//!
//!   1. derives the SRTCP session keys from a DTLS-exported master key;
//!   2. protects an SR + SDES compound packet (E flag, 31-bit index, 10 B tag)
//!      and sends it as a datagram;
//!   3. rejects the same packet when it is replayed;
//!   4. shows how the ROC estimator maps a sequence number after the 16-bit
//!      wrap, and why a late packet must not move the state backwards.
//!
//!   rtc-zig run ch07/13_srtcp
//!   rtc-zig run ch07/13_srtcp -- --host 127.0.0.1 --port 0

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const dtls = @import("../../rtc/dtls.zig");
const rtcp = @import("../../rtc/rtcp.zig");
const srtp = @import("../../rtc/srtp.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(argv, "--host") orelse "127.0.0.1";
    const port = try args.u16Value(argv, "--port", 0);

    var server_socket = try net.bindUdp(ctx.io, host, port);
    defer server_socket.close(ctx.io);
    var client_socket = try net.bindUdp(ctx.io, host, 0);
    defer client_socket.close(ctx.io);
    const server_port = server_socket.address.getPort();

    try ctx.stdout.print(
        "link   : UDP {s}:{d} (server) <-> {s}:{d} (client)\n",
        .{ host, server_port, host, client_socket.address.getPort() },
    );

    // --- Keys: DTLS exporter -> SRTCP labels 0x03/0x04/0x05 ---------------
    var client_random: [32]u8 = undefined;
    ctx.io.random(&client_random);
    var server_random: [32]u8 = undefined;
    ctx.io.random(&server_random);
    var pre_master: [32]u8 = undefined;
    ctx.io.random(&pre_master);
    const master = dtls.masterSecret(&pre_master, &client_random, &server_random);
    const exported = srtp.exportMasterKeys(&master, &client_random, &server_random);
    const keys = srtp.deriveSrtcpSessionKeys(exported.client);

    try printKey(ctx.stdout, "cipher", keys.cipher_key[0..8]);
    try printKey(ctx.stdout, "auth  ", keys.auth_key[0..8]);
    try printKey(ctx.stdout, "salt  ", keys.salt[0..6]);

    // --- An RTCP compound: sender report + SDES CNAME ---------------------
    const sender_report = try rtcp.buildSenderReport(ctx.gpa, .{
        .sender_ssrc = 0x0102_0304,
        .ntp_msw = 0xe000_0000,
        .ntp_lsw = 0x8000_0000,
        .rtp_timestamp = 96_000,
        .packet_count = 10,
        .octet_count = 1600,
    });
    defer ctx.gpa.free(sender_report);
    const sdes = try rtcp.buildSdesCname(ctx.gpa, 0x0102_0304, "zig");
    defer ctx.gpa.free(sdes);
    const parts = [_][]const u8{ sender_report, sdes };
    const compound = try rtcp.concatenate(ctx.gpa, &parts);
    defer ctx.gpa.free(compound);

    try ctx.stdout.print("rtcp   : SR + SDES compound {d} B\n", .{compound.len});

    // --- Protect, send, decrypt, replay ----------------------------------
    var window: srtp.ReplayWindow = .{};
    var buffer: [2048]u8 = undefined;

    const first = try srtp.protectRtcp(ctx.gpa, .{ .keys = keys }, 0, compound);
    defer ctx.gpa.free(first);
    try net.sendDatagram(ctx.io, &client_socket, host, server_port, first);
    try ctx.stdout.print(
        "srtcp  : index 0 -> {d} B (E={s}, tag {d} B, first 8 B clear: {s})\n",
        .{
            first.len,
            yesNo((first[compound.len] & 0x80) != 0),
            first.len - compound.len - 4,
            yesNo(std.mem.eql(u8, compound[0..8], first[0..8])),
        },
    );

    try receiveReport(ctx, &server_socket, &buffer, keys, &window, "first ");

    // The same datagram arrives again.
    try net.sendDatagram(ctx.io, &client_socket, host, server_port, first);
    try receiveReport(ctx, &server_socket, &buffer, keys, &window, "replay");

    // The next index is accepted.
    const second = try srtp.protectRtcp(ctx.gpa, .{ .keys = keys }, 1, compound);
    defer ctx.gpa.free(second);
    try net.sendDatagram(ctx.io, &client_socket, host, server_port, second);
    try receiveReport(ctx, &server_socket, &buffer, keys, &window, "second");

    // --- ROC estimator ----------------------------------------------------
    var estimator: srtp.IndexEstimator = .{};
    try ctx.stdout.writeAll("\nroc    : ");
    for ([_]u16{ 65530, 65535, 2 }) |sequence| {
        const estimated = estimator.estimate(sequence);
        estimator.accept(estimated);
        try ctx.stdout.print("seq {d}->roc {d} index {d}; ", .{
            sequence,
            estimated.roc,
            estimated.index(),
        });
    }
    try ctx.stdout.writeByte('\n');

    const late = estimator.estimate(65534);
    try ctx.stdout.print(
        "roc    : late seq 65534 -> roc {d} index {d}, current roc {d} stays\n",
        .{ late.roc, late.index(), estimator.roc },
    );
}

fn receiveReport(
    ctx: Context,
    socket: *const net.Socket,
    buffer: []u8,
    keys: srtp.SrtcpKeys,
    window: *srtp.ReplayWindow,
    label: []const u8,
) !void {
    const incoming = try net.receiveDatagram(ctx.io, socket, buffer);
    var decoded = srtp.unprotectRtcp(ctx.gpa, .{ .keys = keys }, incoming.data) catch |err| {
        try ctx.stdout.print("result : {s} rejected: {s}\n", .{ label, @errorName(err) });
        return;
    };
    defer decoded.deinit(ctx.gpa);

    const replay = window.checkAndUpdate(decoded.index);
    const status = if (replay) |_| "accepted" else |err| @errorName(err);

    const packets = rtcp.parseCompound(ctx.gpa, decoded.packet) catch |err| {
        try ctx.stdout.print("result : {s} decrypted but unparsable: {s}\n", .{ label, @errorName(err) });
        return;
    };
    defer rtcp.deinitPackets(ctx.gpa, packets);

    try ctx.stdout.print(
        "result : {s} index {d}, {d} B plaintext, {d} RTCP packets, {s}\n",
        .{ label, decoded.index, decoded.packet.len, packets.len, status },
    );
}

fn printKey(writer: *std.Io.Writer, label: []const u8, bytes: []const u8) !void {
    try writer.print("keys   : {s} ", .{label});
    for (bytes) |byte| try writer.print("{x:0>2}", .{byte});
    try writer.writeAll("...\n");
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Protect RTCP with SRTCP and exercise the replay window and ROC state.
        \\
        \\Usage:
        \\  rtc-zig run ch07/13_srtcp [options]
        \\
        \\Options:
        \\  --host <ip>   Bind address for both sockets (default 127.0.0.1)
        \\  --port <n>    Server port, 0 picks an ephemeral one (default 0)
        \\
    );
}

test "lesson replay window and ROC wrap" {
    var window: srtp.ReplayWindow = .{};
    try window.checkAndUpdate(0);
    try std.testing.expectError(error.Replayed, window.checkAndUpdate(0));
    try window.checkAndUpdate(1);

    var estimator: srtp.IndexEstimator = .{};
    for ([_]u16{ 65530, 65535, 2 }) |sequence| {
        estimator.accept(estimator.estimate(sequence));
    }
    try std.testing.expectEqual(@as(u32, 1), estimator.roc);
    try std.testing.expectEqual(@as(u16, 2), estimator.highest_sequence);

    const late = estimator.estimate(65534);
    try std.testing.expectEqual(@as(u32, 0), late.roc);
    try std.testing.expectEqual(@as(u48, 65534), late.index());
}
