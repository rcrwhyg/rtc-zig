//! SRTP over a real UDP socket, keyed from the DTLS key schedule.
//!
//! The chain shown here is the one a WebRTC endpoint uses for media:
//!
//!   X25519 ECDHE -> DTLS master secret
//!     -> RFC 5764 exporter "EXTRACTOR-dtls_srtp" (60 bytes)
//!       -> client/server SRTP master key + salt
//!         -> RFC 3711 key derivation (labels 0x00/0x01/0x02)
//!           -> AES-CM + HMAC-SHA1-80 protected RTP
//!
//! The first RTP packet is protected with the client keys, sent as a datagram
//! and verified on the server. A reply uses the server keys in the other
//! direction, and a tampered packet must fail authentication.
//!
//!   rtc-zig run ch07/12_srtp
//!   rtc-zig run ch07/12_srtp -- --host 127.0.0.1 --port 0

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const dtls = @import("../../rtc/dtls.zig");
const rtp = @import("../../rtc/rtp.zig");
const srtp = @import("../../rtc/srtp.zig");

const opus_payload_type: u8 = 111;
const timestamp_step: u32 = 960;
const client_ssrc: u32 = 0x1111_1111;
const server_ssrc: u32 = 0x2222_2222;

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

    // --- DTLS key schedule ------------------------------------------------
    const client_ecdh = dtls.ecdhe.generate(ctx.io);
    const server_ecdh = dtls.ecdhe.generate(ctx.io);
    var client_random: [32]u8 = undefined;
    ctx.io.random(&client_random);
    var server_random: [32]u8 = undefined;
    ctx.io.random(&server_random);

    const pre_master = try dtls.ecdhe.preMasterSecret(client_ecdh.secret_key, server_ecdh.public_key);
    const master = dtls.masterSecret(&pre_master, &client_random, &server_random);
    try ctx.stdout.print("dtls   : X25519 pre-master {d} B, master secret {d} B\n", .{
        pre_master.len,
        master.len,
    });

    // --- RFC 5764 exporter and RFC 3711 key derivation -------------------
    const exported = srtp.exportMasterKeys(&master, &client_random, &server_random);
    const client_session = srtp.deriveSessionKeys(exported.client);
    const server_session = srtp.deriveSessionKeys(exported.server);

    try printKey(ctx.stdout, "client", exported.client.key, exported.client.salt);
    try printKey(ctx.stdout, "server", exported.server.key, exported.server.salt);

    const client_context = srtp.Context{ .keys = client_session, .ssrc = client_ssrc };
    const server_context = srtp.Context{ .keys = server_session, .ssrc = server_ssrc };

    var buffer: [2048]u8 = undefined;

    // --- Client -> server -------------------------------------------------
    var payload: [160]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @truncate(index *% 7);
    const packet = try rtp.build(ctx.gpa, .{
        .payload_type = opus_payload_type,
        .sequence = 1,
        .timestamp = 0,
        .ssrc = client_ssrc,
    }, &payload);
    defer ctx.gpa.free(packet);

    const protected = try srtp.protect(ctx.gpa, client_context, packet);
    defer ctx.gpa.free(protected);
    try net.sendDatagram(ctx.io, &client_socket, host, server_port, protected);

    try ctx.stdout.print(
        "\nsrtp   : client RTP {d} B -> SRTP {d} B (tag {d} B, header clear: {s})\n",
        .{
            packet.len,
            protected.len,
            protected.len - packet.len,
            yesNo(std.mem.eql(u8, packet[0..12], protected[0..12])),
        },
    );

    const incoming = try net.receiveDatagram(ctx.io, &server_socket, &buffer);
    const decrypted = srtp.unprotect(ctx.gpa, client_context, incoming.data) catch |err| {
        try ctx.stdout.print("srtp   : server rejected packet: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(decrypted);

    const decrypted_payload = decrypted[12..];
    try ctx.stdout.print(
        "srtp   : server decrypted {d} B payload, matches: {s}\n",
        .{ decrypted_payload.len, yesNo(std.mem.eql(u8, decrypted_payload, &payload)) },
    );

    // --- Server -> client -------------------------------------------------
    const reply_payload = "server to client: protected media";
    const reply = try rtp.build(ctx.gpa, .{
        .payload_type = opus_payload_type,
        .sequence = 500,
        .timestamp = timestamp_step,
        .ssrc = server_ssrc,
    }, reply_payload);
    defer ctx.gpa.free(reply);

    const protected_reply = try srtp.protect(ctx.gpa, server_context, reply);
    defer ctx.gpa.free(protected_reply);
    try net.sendDatagram(ctx.io, &server_socket, host, client_socket.address.getPort(), protected_reply);

    const incoming_reply = try net.receiveDatagram(ctx.io, &client_socket, &buffer);
    const decrypted_reply = srtp.unprotect(ctx.gpa, server_context, incoming_reply.data) catch |err| {
        try ctx.stdout.print("srtp   : client rejected reply: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(decrypted_reply);

    try ctx.stdout.print(
        "srtp   : server reply {d} B -> {d} B, client matches: {s}\n",
        .{
            reply.len,
            protected_reply.len,
            yesNo(std.mem.eql(u8, decrypted_reply[12..], reply_payload)),
        },
    );

    // --- Tampering --------------------------------------------------------
    const tampered = try ctx.gpa.dupe(u8, protected);
    defer ctx.gpa.free(tampered);
    tampered[12] ^= 0x01;
    const outcome = if (srtp.unprotect(ctx.gpa, client_context, tampered)) |bytes| blk: {
        ctx.gpa.free(bytes);
        break :blk "accepted";
    } else |err| @errorName(err);

    try ctx.stdout.print("tamper : one payload bit flipped -> {s}\n", .{outcome});
}

fn printKey(writer: *std.Io.Writer, label: []const u8, key: [16]u8, salt: [14]u8) !void {
    try writer.print("keys   : {s} key ", .{label});
    try writeHex(writer, key[0..8]);
    try writer.writeAll("... salt ");
    try writeHex(writer, salt[0..6]);
    try writer.writeAll("...\n");
}

fn writeHex(writer: *std.Io.Writer, data: []const u8) !void {
    for (data) |byte| try writer.print("{x:0>2}", .{byte});
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Derive SRTP keys from a DTLS master secret and protect RTP over UDP.
        \\
        \\Usage:
        \\  rtc-zig run ch07/12_srtp [options]
        \\
        \\Options:
        \\  --host <ip>   Bind address for both sockets (default 127.0.0.1)
        \\  --port <n>    Server port, 0 picks an ephemeral one (default 0)
        \\
    );
}

test "lesson key chain derives distinct directions" {
    const client_random: [32]u8 = @splat(0x11);
    const server_random: [32]u8 = @splat(0x22);
    const master: [48]u8 = @splat(0x33);

    const exported = srtp.exportMasterKeys(&master, &client_random, &server_random);
    const client_session = srtp.deriveSessionKeys(exported.client);
    const server_session = srtp.deriveSessionKeys(exported.server);

    try std.testing.expect(!std.mem.eql(u8, &client_session.cipher_key, &server_session.cipher_key));
    try std.testing.expect(!std.mem.eql(u8, &client_session.salt, &server_session.salt));
    try std.testing.expect(!std.mem.eql(u8, &client_session.auth_key, &server_session.auth_key));
}
