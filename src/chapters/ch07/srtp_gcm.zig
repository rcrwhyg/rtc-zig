//! SRTP and SRTCP with the AES-GCM profile (RFC 7714) over real UDP.
//!
//! AEAD_AES_128_GCM uses a 16-byte key, a 12-byte salt and a full 16-byte
//! tag; there is no separate HMAC key. The nonce is the salt XORed with:
//!
//!   SRTP : 00 00 || SSRC || ROC || SEQ        (12 bytes)
//!   SRTCP: 00 00 || SSRC || 00 00 || 0||index (12 bytes)
//!
//! The associated data is the RTP header for media, and for SRTCP either the
//! first 8 octets plus the E/index word (E=1) or the whole packet plus that
//! word (E=0). The test suite checks this lesson's primitives against the
//! official RFC 7714 section 16/17 vectors.
//!
//!   rtc-zig run ch07/14_srtp_gcm
//!   rtc-zig run ch07/14_srtp_gcm -- --host 127.0.0.1 --port 0

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const dtls = @import("../../rtc/dtls.zig");
const rtp = @import("../../rtc/rtp.zig");
const rtcp = @import("../../rtc/rtcp.zig");
const srtp = @import("../../rtc/srtp.zig");

const opus_payload_type: u8 = 111;
const client_ssrc: u32 = 0x1111_1111;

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

    // --- DTLS exporter for the GCM profile: 2*(16+12) = 56 bytes --------
    var client_random: [32]u8 = undefined;
    ctx.io.random(&client_random);
    var server_random: [32]u8 = undefined;
    ctx.io.random(&server_random);
    var pre_master: [32]u8 = undefined;
    ctx.io.random(&pre_master);
    const master = dtls.masterSecret(&pre_master, &client_random, &server_random);
    const exported = srtp.exportGcmMasterKeys(&master, &client_random, &server_random);

    const media_keys = srtp.deriveGcmSessionKeys(exported.client);
    const control_keys = srtp.deriveGcmSrtcpSessionKeys(exported.client);

    try ctx.stdout.print("keys   : exporter 56 B (key 16 + salt 12 per direction)\n", .{});
    try printKey(ctx.stdout, "srtp ", media_keys);
    try printKey(ctx.stdout, "srtcp", control_keys);

    var buffer: [2048]u8 = undefined;

    // --- SRTP -------------------------------------------------------------
    var payload: [160]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @truncate(index *% 11);
    const packet = try rtp.build(ctx.gpa, .{
        .payload_type = opus_payload_type,
        .sequence = 4000,
        .timestamp = 960,
        .ssrc = client_ssrc,
    }, &payload);
    defer ctx.gpa.free(packet);

    const protected = try srtp.protectGcm(ctx.gpa, .{ .keys = media_keys, .ssrc = client_ssrc }, packet);
    defer ctx.gpa.free(protected);
    try net.sendDatagram(ctx.io, &client_socket, host, server_port, protected);

    try ctx.stdout.print(
        "\nrtp    : {d} B -> {d} B (header {d} clear, tag {d} B)\n",
        .{ packet.len, protected.len, 12, protected.len - packet.len },
    );

    const incoming = try net.receiveDatagram(ctx.io, &server_socket, &buffer);
    const decrypted = srtp.unprotectGcm(ctx.gpa, .{ .keys = media_keys, .ssrc = client_ssrc }, incoming.data) catch |err| {
        try ctx.stdout.print("result : server rejected media: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(decrypted);
    try ctx.stdout.print(
        "result : server decrypted {d} B, matches: {s}\n",
        .{ decrypted.len - 12, yesNo(std.mem.eql(u8, decrypted[12..], &payload)) },
    );

    // --- SRTCP ------------------------------------------------------------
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

    const srtcp = try srtp.protectRtcpGcm(ctx.gpa, control_keys, 9, true, compound);
    defer ctx.gpa.free(srtcp);
    try net.sendDatagram(ctx.io, &client_socket, host, server_port, srtcp);

    try ctx.stdout.print(
        "srtcp  : {d} B -> {d} B (E=1, index 9, tag {d} B)\n",
        .{ compound.len, srtcp.len, srtp.gcm_tag_length },
    );

    const incoming_rtcp = try net.receiveDatagram(ctx.io, &server_socket, &buffer);
    var decoded = srtp.unprotectRtcpGcm(ctx.gpa, control_keys, incoming_rtcp.data) catch |err| {
        try ctx.stdout.print("result : server rejected control: {s}\n", .{@errorName(err)});
        return;
    };
    defer decoded.deinit(ctx.gpa);

    const packets = try rtcp.parseCompound(ctx.gpa, decoded.packet);
    defer rtcp.deinitPackets(ctx.gpa, packets);
    try ctx.stdout.print(
        "result : server index {d}, {d} RTCP packets, matches: {s}\n",
        .{
            decoded.index,
            packets.len,
            yesNo(std.mem.eql(u8, decoded.packet, compound)),
        },
    );

    // --- Tagging only (E=0) ----------------------------------------------
    const tagged = try srtp.protectRtcpGcm(ctx.gpa, control_keys, 10, false, compound);
    defer ctx.gpa.free(tagged);
    var clear = try srtp.unprotectRtcpGcm(ctx.gpa, control_keys, tagged);
    defer clear.deinit(ctx.gpa);
    try ctx.stdout.print(
        "tag    : E=0 keeps the payload clear ({d} B -> {d} B), decoded E={s}, matches: {s}\n",
        .{
            compound.len,
            tagged.len,
            yesNo(clear.encrypted),
            yesNo(std.mem.eql(u8, clear.packet, compound)),
        },
    );

    // --- AES-256-GCM uses the same framing with a 32-byte key ----------
    const exported256 = srtp.exportGcm256MasterKeys(&master, &client_random, &server_random);
    const media256 = srtp.deriveGcm256SessionKeys(exported256.client);

    const protected256 = try srtp.protectGcm256(ctx.gpa, .{ .keys = media256, .ssrc = client_ssrc }, packet);
    defer ctx.gpa.free(protected256);
    const decrypted256 = try srtp.unprotectGcm256(ctx.gpa, .{ .keys = media256, .ssrc = client_ssrc }, protected256);
    defer ctx.gpa.free(decrypted256);

    try ctx.stdout.print(
        "aes256 : exporter {d} B (key 32 + salt 12 per direction), SRTP {d} B, round trip: {s}\n",
        .{
            2 * (srtp.gcm_key_length_256 + srtp.gcm_salt_length),
            protected256.len,
            yesNo(std.mem.eql(u8, decrypted256, packet)),
        },
    );

    // --- Tampering --------------------------------------------------------
    const tampered = try ctx.gpa.dupe(u8, protected);
    defer ctx.gpa.free(tampered);
    tampered[12] ^= 0x01;
    const outcome = if (srtp.unprotectGcm(ctx.gpa, .{ .keys = media_keys, .ssrc = client_ssrc }, tampered)) |bytes| blk: {
        ctx.gpa.free(bytes);
        break :blk "accepted";
    } else |err| @errorName(err);
    try ctx.stdout.print(
        "\ntamper : one ciphertext bit -> {s} (HMAC profile uses {d} B tags, GCM {d} B)\n",
        .{ outcome, srtp.auth_tag_length, srtp.gcm_tag_length },
    );
}

fn printKey(writer: *std.Io.Writer, label: []const u8, keys: srtp.GcmSessionKeys) !void {
    try writer.print("keys   : {s} key ", .{label});
    try writeHex(writer, keys.key[0..8]);
    try writer.writeAll("... salt ");
    try writeHex(writer, &keys.salt);
    try writer.writeByte('\n');
}

fn writeHex(writer: *std.Io.Writer, data: []const u8) !void {
    for (data) |byte| try writer.print("{x:0>2}", .{byte});
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Protect RTP and RTCP with the RFC 7714 AES-GCM profile over UDP.
        \\
        \\Usage:
        \\  rtc-zig run ch07/14_srtp_gcm [options]
        \\
        \\Options:
        \\  --host <ip>   Bind address for both sockets (default 127.0.0.1)
        \\  --port <n>    Server port, 0 picks an ephemeral one (default 0)
        \\
    );
}

test "lesson GCM keys are direction and purpose separated" {
    const master = srtp.GcmMasterKeys{
        .key = @splat(0x10),
        .salt = @splat(0x20),
    };
    const media = srtp.deriveGcmSessionKeys(master);
    const control = srtp.deriveGcmSrtcpSessionKeys(master);
    try std.testing.expect(!std.mem.eql(u8, &media.key, &control.key));
    try std.testing.expect(!std.mem.eql(u8, &media.salt, &control.salt));
}
