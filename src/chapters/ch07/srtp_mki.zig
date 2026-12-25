//! SRTP Master Key Identifier (MKI) and key rotation.
//!
//! RFC 3711 lets each packet carry a Master Key Identifier between the
//! protected packet and the authentication tag:
//!
//!     [ RTP | MKI | auth tag ]        [ RTCP | E||index | MKI | auth tag ]
//!
//! The MKI is neither encrypted nor authenticated, so the receiver must read
//! it before it can verify anything. That is the point: during a re-key the
//! receiver keeps several master keys alive and picks one by MKI. This lesson:
//!
//!   1. derives two SRTP contexts from two master keys with 4-byte MKIs;
//!   2. sends a packet under key A, rotates, then sends one under key B;
//!   3. shows that a packet under key B fails under key A with `MkiMismatch`;
//!   4. shows that the same payload yields the same tag under two MKIs, which
//!      is why the MKI is not protected (corrupting it cannot forge data);
//!   5. applies the same layout to SRTCP.
//!
//!   rtc-zig run ch07/18_srtp_mki
//!   rtc-zig run ch07/18_srtp_mki -- --host 127.0.0.1 --port 0

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const rtp = @import("../../rtc/rtp.zig");
const rtcp = @import("../../rtc/rtcp.zig");
const srtp = @import("../../rtc/srtp.zig");

const mki_a = [_]u8{ 0x01, 0xa2, 0xb3, 0xc4 };
const mki_b = [_]u8{ 0x01, 0xa2, 0xb3, 0xc5 };
const ssrc: u32 = 0x0bad_cafe;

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

    // --- Two master keys, two MKIs ---------------------------------------
    var master_a: [srtp.cipher_key_length]u8 = undefined;
    ctx.io.random(&master_a);
    var salt_a: [srtp.salt_length]u8 = undefined;
    ctx.io.random(&salt_a);
    var master_b: [srtp.cipher_key_length]u8 = undefined;
    ctx.io.random(&master_b);
    var salt_b: [srtp.salt_length]u8 = undefined;
    ctx.io.random(&salt_b);

    const keys_a = srtp.deriveSessionKeys(.{ .key = master_a, .salt = salt_a });
    const keys_b = srtp.deriveSessionKeys(.{ .key = master_b, .salt = salt_b });

    var hex_buffer: [16]u8 = undefined;
    try ctx.stdout.print(
        "keys   : A mki {s} cipher {x:0>2}{x:0>2}..\n",
        .{ hexText(&hex_buffer, &mki_a), keys_a.cipher_key[0], keys_a.cipher_key[1] },
    );
    try ctx.stdout.print(
        "keys   : B mki {s} cipher {x:0>2}{x:0>2}..\n",
        .{ hexText(&hex_buffer, &mki_b), keys_b.cipher_key[0], keys_b.cipher_key[1] },
    );

    // The receiver's key table. MKI length and position are fixed for the
    // lifetime of the session, so the table can find the field before it
    // knows which key to use.
    const table = [_]Entry{
        .{ .mki = &mki_a, .context = .{ .keys = keys_a, .ssrc = ssrc, .mki = &mki_a } },
        .{ .mki = &mki_b, .context = .{ .keys = keys_b, .ssrc = ssrc, .mki = &mki_b } },
    };

    var buffer: [2048]u8 = undefined;

    // --- Key A, rotate, key B --------------------------------------------
    const payloads = [_][]const u8{ "frame 1: before rotation", "frame 2: after rotation" };
    for (payloads, 0..) |payload, index| {
        const keys = if (index == 0) keys_a else keys_b;
        const mki: []const u8 = if (index == 0) &mki_a else &mki_b;

        const packet = try rtp.build(ctx.gpa, .{
            .payload_type = 111,
            .sequence = @intCast(index + 1),
            .timestamp = @intCast(index * 3000),
            .ssrc = ssrc,
        }, payload);
        defer ctx.gpa.free(packet);

        const protected = try srtp.protect(ctx.gpa, .{
            .keys = keys,
            .ssrc = ssrc,
            .mki = mki,
        }, packet);
        defer ctx.gpa.free(protected);

        try ctx.stdout.print(
            "send   : seq {d} under key {s}: {d} B -> {d} B (+{d} B MKI)\n",
            .{ index + 1, if (index == 0) "A" else "B", packet.len, protected.len, mki.len },
        );
        try net.sendDatagram(ctx.io, &client_socket, host, server_port, protected);
        try receiveSrtp(ctx, &server_socket, &buffer, &table);
    }

    // --- Failure modes ----------------------------------------------------
    const probe = try rtp.build(ctx.gpa, .{
        .payload_type = 111,
        .sequence = 3,
        .timestamp = 6000,
        .ssrc = ssrc,
    }, "probe");
    defer ctx.gpa.free(probe);

    const under_b = try srtp.protect(ctx.gpa, .{
        .keys = keys_b,
        .ssrc = ssrc,
        .mki = &mki_b,
    }, probe);
    defer ctx.gpa.free(under_b);

    try reportError(ctx, "key A on a key B packet", .{
        .keys = keys_a,
        .ssrc = ssrc,
        .mki = &mki_a,
    }, under_b);

    // Same keys, wrong MKI: selection really is driven by the MKI.
    const relabelled = try srtp.protect(ctx.gpa, .{
        .keys = keys_a,
        .ssrc = ssrc,
        .mki = &mki_b,
    }, probe);
    defer ctx.gpa.free(relabelled);

    try reportError(ctx, "key A relabelled with MKI B", .{
        .keys = keys_a,
        .ssrc = ssrc,
        .mki = &mki_a,
    }, relabelled);

    // --- The MKI is not authenticated ------------------------------------
    const tagged_a = try srtp.protect(ctx.gpa, .{
        .keys = keys_a,
        .ssrc = ssrc,
        .mki = &mki_a,
    }, probe);
    defer ctx.gpa.free(tagged_a);

    const tagged_b = try srtp.protect(ctx.gpa, .{
        .keys = keys_a,
        .ssrc = ssrc,
        .mki = &mki_b,
    }, probe);
    defer ctx.gpa.free(tagged_b);

    const tag_a = tagged_a[tagged_a.len - srtp.auth_tag_length ..];
    const tag_b = tagged_b[tagged_b.len - srtp.auth_tag_length ..];
    try ctx.stdout.print(
        "check  : same keys, MKI A vs MKI B -> tags {s}\n",
        .{if (std.mem.eql(u8, tag_a, tag_b)) "identical (MKI not authenticated)" else "differ"},
    );

    // --- SRTCP uses the same layout --------------------------------------
    const report = try rtcp.buildReceiverReport(ctx.gpa, .{ .reporter_ssrc = 0x5566_7788 });
    defer ctx.gpa.free(report);

    const srtcp_context = srtp.RtcpContext{
        .keys = srtp.deriveSrtcpSessionKeys(.{ .key = master_b, .salt = salt_b }),
        .mki = &mki_b,
    };
    const srtcp = try srtp.protectRtcp(ctx.gpa, srtcp_context, 7, report);
    defer ctx.gpa.free(srtcp);

    try ctx.stdout.print(
        "srtcp  : index 7 {d} B -> {d} B (+4 B index, +{d} B MKI)\n",
        .{ report.len, srtcp.len, mki_b.len },
    );
    try net.sendDatagram(ctx.io, &client_socket, host, server_port, srtcp);
    try receiveSrtcp(ctx, &server_socket, &buffer, srtcp_context);

    // --- AEAD profiles put the MKI *after* the tag -----------------------
    var gcm_salt: [srtp.gcm_salt_length]u8 = undefined;
    ctx.io.random(&gcm_salt);
    const gcm_keys = srtp.deriveGcmSessionKeys(.{ .key = master_b, .salt = gcm_salt });
    const gcm_context = srtp.GcmContext{
        .keys = gcm_keys,
        .ssrc = ssrc,
        .mki = &mki_b,
    };

    const gcm_packet = try rtp.build(ctx.gpa, .{
        .payload_type = 111,
        .sequence = 9,
        .timestamp = 27_000,
        .ssrc = ssrc,
    }, "gcm mki");
    defer ctx.gpa.free(gcm_packet);

    const gcm_protected = try srtp.protectGcm(ctx.gpa, gcm_context, gcm_packet);
    defer ctx.gpa.free(gcm_protected);

    // RFC 7714 8.2: [RTP | ciphertext | AEAD tag | MKI]. The tag is the 16
    // bytes before the MKI, so the layouts differ between the profiles.
    try ctx.stdout.print(
        "gcm    : {d} B -> {d} B (tag then MKI), last {d} B: {s}\n",
        .{
            gcm_packet.len,
            gcm_protected.len,
            mki_b.len,
            if (std.mem.eql(u8, &mki_b, gcm_protected[gcm_protected.len - mki_b.len ..])) "MKI" else "unexpected",
        },
    );

    const gcm_plain = try srtp.unprotectGcm(ctx.gpa, gcm_context, gcm_protected);
    defer ctx.gpa.free(gcm_plain);
    try ctx.stdout.print(
        "gcm    : round trip: {s}\n",
        .{if (std.mem.eql(u8, gcm_packet, gcm_plain)) "yes" else "no"},
    );

    const gcm_wrong = try ctx.gpa.dupe(u8, gcm_protected);
    defer ctx.gpa.free(gcm_wrong);
    gcm_wrong[gcm_wrong.len - 1] ^= 0x01;
    try reportErrorGcm(ctx, "wrong MKI on a GCM packet", gcm_context, gcm_wrong);
}

const Entry = struct {
    mki: []const u8,
    context: srtp.Context,
};

fn receiveSrtp(
    ctx: Context,
    socket: *const net.Socket,
    buffer: []u8,
    table: []const Entry,
) !void {
    const incoming = try net.receiveDatagram(ctx.io, socket, buffer);
    const mki_length = table[0].mki.len;

    // The MKI sits between the protected packet and the tag, so it can be
    // located from the tail without decrypting anything.
    if (incoming.data.len < 12 + mki_length + srtp.auth_tag_length) {
        try ctx.stdout.writeAll("recv   : datagram too short\n");
        return;
    }
    const offset = incoming.data.len - srtp.auth_tag_length - mki_length;
    const received_mki = incoming.data[offset..][0..mki_length];

    var hex_buffer: [16]u8 = undefined;
    for (table) |entry| {
        if (!std.mem.eql(u8, entry.mki, received_mki)) continue;
        const plain = srtp.unprotect(ctx.gpa, entry.context, incoming.data) catch |err| {
            try ctx.stdout.print(
                "recv   : mki {s} -> {s}\n",
                .{ hexText(&hex_buffer, received_mki), @errorName(err) },
            );
            return;
        };
        defer ctx.gpa.free(plain);

        const header = try rtp.parse(ctx.gpa, plain);
        defer ctx.gpa.free(header.csrc);
        try ctx.stdout.print(
            "recv   : mki {s} -> {d} B plaintext, payload \"{s}\"\n",
            .{ hexText(&hex_buffer, received_mki), plain.len, header.payload },
        );
        return;
    }

    try ctx.stdout.print(
        "recv   : unknown mki {s}, no master key\n",
        .{hexText(&hex_buffer, received_mki)},
    );
}

fn receiveSrtcp(
    ctx: Context,
    socket: *const net.Socket,
    buffer: []u8,
    context: srtp.RtcpContext,
) !void {
    const incoming = try net.receiveDatagram(ctx.io, socket, buffer);
    var decoded = srtp.unprotectRtcp(ctx.gpa, context, incoming.data) catch |err| {
        try ctx.stdout.print("recv   : srtcp rejected: {s}\n", .{@errorName(err)});
        return;
    };
    defer decoded.deinit(ctx.gpa);

    const packets = rtcp.parseCompound(ctx.gpa, decoded.packet) catch |err| {
        try ctx.stdout.print("recv   : srtcp decrypted but unparsable: {s}\n", .{@errorName(err)});
        return;
    };
    defer rtcp.deinitPackets(ctx.gpa, packets);

    try ctx.stdout.print(
        "recv   : srtcp index {d}, {d} B plaintext, E={s}, {d} RTCP packets\n",
        .{
            decoded.index,
            decoded.packet.len,
            if (decoded.encrypted) "1" else "0",
            packets.len,
        },
    );
}

fn reportError(ctx: Context, label: []const u8, context: srtp.Context, packet: []const u8) !void {
    const plain = srtp.unprotect(ctx.gpa, context, packet) catch |err| {
        try ctx.stdout.print("check  : {s} -> {s}\n", .{ label, @errorName(err) });
        return;
    };
    ctx.gpa.free(plain);
    try ctx.stdout.print("check  : {s} -> accepted (unexpected)\n", .{label});
}

fn reportErrorGcm(ctx: Context, label: []const u8, context: srtp.GcmContext, packet: []const u8) !void {
    const plain = srtp.unprotectGcm(ctx.gpa, context, packet) catch |err| {
        try ctx.stdout.print("check  : {s} -> {s}\n", .{ label, @errorName(err) });
        return;
    };
    ctx.gpa.free(plain);
    try ctx.stdout.print("check  : {s} -> accepted (unexpected)\n", .{label});
}

fn hexText(buffer: []u8, bytes: []const u8) []const u8 {
    const alphabet = "0123456789abcdef";
    var length: usize = 0;
    for (bytes) |byte| {
        if (length + 2 > buffer.len) break;
        buffer[length] = alphabet[byte >> 4];
        buffer[length + 1] = alphabet[byte & 0x0f];
        length += 2;
    }
    return buffer[0..length];
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Rotate SRTP master keys by Master Key Identifier over a UDP link.
        \\
        \\Usage:
        \\  rtc-zig run ch07/18_srtp_mki [options]
        \\
        \\Options:
        \\  --host <ip>   Bind address for both sockets (default 127.0.0.1)
        \\  --port <n>    Server port, 0 picks an ephemeral one (default 0)
        \\
    );
}

test "same keys and payload produce the same tag under different MKIs" {
    const gpa = std.testing.allocator;
    const master = srtp.MasterKeys{ .key = @splat(0x11), .salt = @splat(0x22) };
    const keys = srtp.deriveSessionKeys(master);

    const packet = try rtp.build(gpa, .{ .sequence = 1, .ssrc = ssrc }, "payload");
    defer gpa.free(packet);

    const first = try srtp.protect(gpa, .{ .keys = keys, .ssrc = ssrc, .mki = &mki_a }, packet);
    defer gpa.free(first);
    const second = try srtp.protect(gpa, .{ .keys = keys, .ssrc = ssrc, .mki = &mki_b }, packet);
    defer gpa.free(second);

    try std.testing.expectEqual(packet.len + mki_a.len + srtp.auth_tag_length, first.len);
    try std.testing.expectEqualSlices(
        u8,
        first[first.len - srtp.auth_tag_length ..],
        second[second.len - srtp.auth_tag_length ..],
    );
    try std.testing.expectError(
        error.MkiMismatch,
        srtp.unprotect(gpa, .{ .keys = keys, .ssrc = ssrc, .mki = &mki_a }, second),
    );
}
