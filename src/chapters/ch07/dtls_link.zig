//! DTLS 1.2 over a real UDP socket: fragmented first flight and retransmission.
//!
//! The in-memory lesson (`ch07/06_dtls`) shows the cookie exchange and the key
//! schedule. This one exercises the two pieces that only matter on a lossy
//! transport:
//!
//!   * the ClientHello is split into two handshake fragments; the first
//!     datagram is missing its tail, so the receiver buffers it;
//!   * the first flight's retransmission timer expires and both fragments are
//!     sent again, after which the reassembler has all the bytes;
//!   * the cookie exchange completes over the same datagram socket.
//!
//! Time is virtual: the lesson advances a counter to 1000 ms instead of
//! sleeping, so the retransmission path is deterministic. Certificates and
//! signatures are still out of scope; see `src/rtc/dtls.zig`.
//!
//!   rtc-zig run ch07/11_dtls_link
//!   rtc-zig run ch07/11_dtls_link -- --host 127.0.0.1 --port 0

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const dtls = @import("../../rtc/dtls.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(argv, "--host") orelse "127.0.0.1";
    const port = try args.u16Value(argv, "--port", 0);

    var server = try net.bindUdp(ctx.io, host, port);
    defer server.close(ctx.io);
    var client = try net.bindUdp(ctx.io, host, 0);
    defer client.close(ctx.io);
    const server_port = server.address.getPort();

    try ctx.stdout.print(
        "link   : UDP {s}:{d} (server) <-> {s}:{d} (client)\n",
        .{ host, server_port, host, client.address.getPort() },
    );

    var client_random: [32]u8 = undefined;
    ctx.io.random(&client_random);
    const suites = [_]u16{
        dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256,
        dtls.cipher_suite.ecdhe_rsa_aes_128_gcm_sha256,
    };

    // --- ClientHello #0, split into two fragments ------------------------
    const ch0_body = try dtls.buildClientHello(ctx.gpa, .{
        .random = client_random,
        .cipher_suites = &suites,
    });
    defer ctx.gpa.free(ch0_body);

    const fragment_size = @max(1, (ch0_body.len + 1) / 2);
    const fragments = try dtls.buildHandshakeFragments(
        ctx.gpa,
        dtls.handshake_type.client_hello,
        0,
        ch0_body,
        fragment_size,
    );
    defer dtls.deinitFragments(ctx.gpa, fragments);

    try ctx.stdout.print(
        "\nflight : ClientHello #0 body {d} B, {d} fragments of <= {d} B\n",
        .{ ch0_body.len, fragments.len, fragment_size },
    );

    var reassembler = dtls.HandshakeReassembler.init(ctx.gpa, 64 * 1024);
    defer reassembler.deinit();

    var buffer: [1500]u8 = undefined;

    // Only the first fragment reaches the peer; the rest is "lost".
    try sendRecord(ctx, &client, host, server_port, 0, fragments[0]);
    const partial = try receiveHandshake(ctx, &server, &reassembler, &buffer);
    if (partial) |bytes| ctx.gpa.free(bytes);
    try ctx.stdout.print(
        "frag   : server buffered 1/{d} fragments, message complete: {s}\n",
        .{ fragments.len, yesNo(partial != null) },
    );

    // --- Retransmission timer --------------------------------------------
    var flight: dtls.Flight = .{};
    flight.arm(0);
    const now_ms: u64 = 1000;
    try ctx.stdout.print(
        "timer  : armed at 0 ms for {d} ms, expired at {d} ms: {s}\n",
        .{ flight.initial_timeout_ms, now_ms, yesNo(flight.expired(now_ms)) },
    );
    _ = flight.noteRetransmit(now_ms);
    try ctx.stdout.print(
        "timer  : retransmit #{d}, next timeout {d} ms\n",
        .{ flight.retries, flight.timeout_ms },
    );

    for (fragments, 0..) |fragment, index| {
        try sendRecord(ctx, &client, host, server_port, 1 + @as(u48, @intCast(index)), fragment);
    }

    var complete: ?[]u8 = null;
    var received: usize = 0;
    while (received < fragments.len and complete == null) {
        const done = try receiveHandshake(ctx, &server, &reassembler, &buffer);
        received += 1;
        if (done) |bytes| complete = bytes;
    }

    const hello_message = complete orelse {
        try ctx.stdout.writeAll("frag   : message never completed\n");
        return;
    };
    defer ctx.gpa.free(hello_message);

    var hello = try dtls.parseClientHello(ctx.gpa, hello_message[dtls.handshake_header_length..]);
    defer hello.deinit(ctx.gpa);

    try ctx.stdout.print(
        "frag   : server reassembled {d} datagrams -> {d} B handshake, sequence {d}\n",
        .{
            received + 1,
            hello_message.len,
            (@as(u16, hello_message[4]) << 8) | hello_message[5],
        },
    );
    try ctx.stdout.print(
        "hello  : version 0x{x:0>4}, suites {d}, session {d} B, cookie {d} B\n",
        .{ hello.version, hello.cipher_suites.len, hello.session_id.len, hello.cookie.len },
    );

    // --- HelloVerifyRequest and the cookie echo --------------------------
    var cookie: [16]u8 = undefined;
    ctx.io.random(&cookie);
    const hvr_body = try dtls.buildHelloVerifyRequest(ctx.gpa, dtls.protocol_version.dtls1_2, &cookie);
    defer ctx.gpa.free(hvr_body);
    const hvr = try dtls.buildHandshake(ctx.gpa, dtls.handshake_type.hello_verify_request, 0, hvr_body);
    defer ctx.gpa.free(hvr);
    try sendRecord(ctx, &server, host, client.address.getPort(), 0, hvr);

    const verify_reply = try net.receiveDatagram(ctx.io, &client, &buffer);
    const verify_records = try dtls.parseRecords(ctx.gpa, verify_reply.data);
    defer ctx.gpa.free(verify_records);
    const verify_message = try dtls.parseHandshake(verify_records[0].fragment);
    var verify = try dtls.parseHelloVerifyRequest(ctx.gpa, verify_message.body);
    defer verify.deinit(ctx.gpa);

    try ctx.stdout.print(
        "cookie : HelloVerifyRequest {d} B, cookie {d} B\n",
        .{ verify_records[0].fragment.len, verify.cookie.len },
    );

    const ch1_body = try dtls.buildClientHello(ctx.gpa, .{
        .random = client_random,
        .cookie = &cookie,
        .cipher_suites = &suites,
    });
    defer ctx.gpa.free(ch1_body);
    const ch1 = try dtls.buildHandshake(ctx.gpa, dtls.handshake_type.client_hello, 1, ch1_body);
    defer ctx.gpa.free(ch1);
    try sendRecord(ctx, &client, host, server_port, 3, ch1);

    const echoed_message = (try receiveHandshake(ctx, &server, &reassembler, &buffer)) orelse {
        try ctx.stdout.writeAll("cookie : second ClientHello did not complete\n");
        return;
    };
    defer ctx.gpa.free(echoed_message);
    var echoed = try dtls.parseClientHello(ctx.gpa, echoed_message[dtls.handshake_header_length..]);
    defer echoed.deinit(ctx.gpa);

    try ctx.stdout.print(
        "cookie : ClientHello #1 {d} B, echoed cookie {d} B, matches: {s}\n",
        .{
            echoed_message.len,
            echoed.cookie.len,
            yesNo(std.mem.eql(u8, echoed.cookie, &cookie)),
        },
    );

    try ctx.stdout.print(
        "\nresult : {d}/{d} fragments reassembled, {d} retransmission(s), handshake continues over UDP\n",
        .{ fragments.len, fragments.len, flight.retries },
    );
}

/// Wraps one handshake message in a DTLS record and sends it as a datagram.
fn sendRecord(
    ctx: Context,
    socket: *const net.Socket,
    host: []const u8,
    port: u16,
    record_sequence: u48,
    handshake_message: []const u8,
) !void {
    const record = try dtls.buildRecord(
        ctx.gpa,
        dtls.content_type.handshake,
        0,
        record_sequence,
        dtls.protocol_version.dtls1_2,
        handshake_message,
    );
    defer ctx.gpa.free(record);
    try net.sendDatagram(ctx.io, socket, host, port, record);
}

/// Receives one datagram, feeds its handshake fragment to the reassembler and
/// returns a complete message when this fragment closes one.
fn receiveHandshake(
    ctx: Context,
    socket: *const net.Socket,
    reassembler: *dtls.HandshakeReassembler,
    buffer: []u8,
) !?[]u8 {
    const incoming = try net.receiveDatagram(ctx.io, socket, buffer);
    const records = try dtls.parseRecords(ctx.gpa, incoming.data);
    defer ctx.gpa.free(records);

    for (records) |record| {
        if (record.content_type != dtls.content_type.handshake) continue;
        try reassembler.add(try dtls.parseHandshake(record.fragment));
    }
    return reassembler.next();
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Exercise DTLS handshake fragmentation and retransmission over UDP.
        \\
        \\Usage:
        \\  rtc-zig run ch07/11_dtls_link [options]
        \\
        \\Options:
        \\  --host <ip>   Bind address for both sockets (default 127.0.0.1)
        \\  --port <n>    Server port, 0 picks an ephemeral one (default 0)
        \\
    );
}

test "lesson builds a two-fragment ClientHello" {
    const gpa = std.testing.allocator;
    const suites = [_]u16{dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256};
    var random: [32]u8 = @splat(0x42);
    random[31] = 0x99;

    const body = try dtls.buildClientHello(gpa, .{ .random = random, .cipher_suites = &suites });
    defer gpa.free(body);

    const fragment_size = @max(1, (body.len + 1) / 2);
    const fragments = try dtls.buildHandshakeFragments(
        gpa,
        dtls.handshake_type.client_hello,
        0,
        body,
        fragment_size,
    );
    defer dtls.deinitFragments(gpa, fragments);

    try std.testing.expectEqual(@as(usize, 2), fragments.len);

    var reassembler = dtls.HandshakeReassembler.init(gpa, 4096);
    defer reassembler.deinit();

    try reassembler.add(try dtls.parseHandshake(fragments[1]));
    try std.testing.expect(reassembler.next() == null);
    try reassembler.add(try dtls.parseHandshake(fragments[0]));

    const message = reassembler.next().?;
    defer gpa.free(message);
    var hello = try dtls.parseClientHello(gpa, message[dtls.handshake_header_length..]);
    defer hello.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &random, &hello.random);
    try std.testing.expectEqual(@as(usize, 1), hello.cipher_suites.len);
}
