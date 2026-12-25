//! TURN over TCP (RFC 6062): control connection, Connect, ConnectionBind and
//! the raw byte relay.
//!
//! TURN's UDP allocation relays datagrams; a TCP allocation relays whole TCP
//! connections. The client talks STUN to the server over a *control*
//! connection, asks the server to connect to a peer with Connect, and then
//! binds a second TCP connection with ConnectionBind. Once bound, bytes flow
//! as-is in both directions.
//!
//!   client A --STUN--> TURN control connection --Connect--> peer B
//!            --ConnectionBind on a second TCP connection--> relayed bytes
//!
//!   1. Allocate with REQUESTED-TRANSPORT=6 (TCP);
//!   2. Connect to B; the server opens the outgoing connection and returns
//!      CONNECTION-ID;
//!   3. a second TCP connection sends ConnectionBind with that id;
//!   4. A -> B and B -> A payloads pass through the relay unchanged.
//!
//! STUN over TCP is framed by its own 20-byte header (no RFC 4571 prefix).
//!
//!   rtc-zig run ch07/27_turn_tcp
//!   rtc-zig run ch07/27_turn_tcp -- --host 127.0.0.1

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const stun = @import("../../rtc/stun.zig");
const turn = @import("../../rtc/turn.zig");
const turn_server = @import("../../rtc/turn_server.zig");

const realm = "example.org";
const username = "alice";
const password = "alice-secret";
const users = [_]turn.User{.{ .username = username, .password = password, .max_allocations = 2 }};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(argv, "--host") orelse "127.0.0.1";
    const gpa = ctx.gpa;

    // TURN control listener, TCP relay listener and the peer application.
    var control_bind = try net.parseAddress(host, 0);
    var control_listener = try control_bind.listen(ctx.io, .{});
    defer control_listener.deinit(ctx.io);
    var relay_bind = try net.parseAddress(host, 0);
    var relay_listener = try relay_bind.listen(ctx.io, .{});
    defer relay_listener.deinit(ctx.io);
    var peer_bind = try net.parseAddress(host, 0);
    var peer_listener = try peer_bind.listen(ctx.io, .{});
    defer peer_listener.deinit(ctx.io);

    const control_port = control_listener.socket.address.getPort();
    const relay_address = toStunAddress(relay_listener.socket.address);
    const peer_address = toStunAddress(peer_listener.socket.address);

    var server = try turn_server.Server.init(gpa, ctx.io, .{ .realm = realm, .users = &users });
    defer server.deinit();

    const nonce = server.currentNonce(0);
    const auth = turn.authForKey(username, realm, nonce.slice(), password);
    const offer = turn_server.RelayOffer{ .primary = relay_address };

    try ctx.stdout.print(
        "link    : TURN control {s}:{d}, relay {s}:{d}, peer {s}:{d}\n",
        .{ host, control_port, host, relay_address.port, host, peer_address.port },
    );

    // --- 1. Control connection and Allocate ------------------------------
    var control_client = try net.connect(ctx.io, host, control_port, 0);
    defer control_client.close(ctx.io);
    var control_server = try control_listener.accept(ctx.io);
    defer control_server.close(ctx.io);
    const control_from = toStunAddress(control_server.socket.address);

    var server_buffer: [2048]u8 = undefined;
    var client_buffer: [2048]u8 = undefined;

    const allocate = try turn.buildAllocateRequestWith(gpa, tid(1), auth, .{
        .transport_protocol = turn.transport.tcp,
    });
    defer gpa.free(allocate);
    try net.writeStunFrame(ctx.io, control_client, allocate);

    const allocate_request = try net.readStunFrame(ctx.io, &control_server, &server_buffer);
    {
        var reply = try server.handle(allocate_request, control_from, 0, offer);
        defer reply.deinit(gpa);
        try net.writeStunFrame(ctx.io, control_server, reply.response.?);
    }
    const allocate_response = try net.readStunFrame(ctx.io, &control_client, &client_buffer);
    const allocation = try turn.parseAllocateResponse(gpa, allocate_response, auth.key[0..]);
    try ctx.stdout.print(
        "allocate: {d} B -> relay {s}:{d}, transport tcp\n",
        .{ allocate.len, host, allocation.relayed.port },
    );

    // --- 2. Connect to the peer ------------------------------------------
    const connect_request = try turn.buildConnectRequest(gpa, tid(2), peer_address, auth);
    defer gpa.free(connect_request);
    try net.writeStunFrame(ctx.io, control_client, connect_request);

    const connect_message = try net.readStunFrame(ctx.io, &control_server, &server_buffer);
    var connection_id: u32 = 0;
    {
        var reply = try server.handle(connect_message, control_from, 0, offer);
        defer reply.deinit(gpa);
        connection_id = reply.connection_id orelse return error.NoConnection;
        try ctx.stdout.print("connect : A asks for peer :{d}, pending id {d}\n", .{
            peer_address.port,
            connection_id,
        });
    }

    // The runtime owns the socket: open the peer connection, then report the
    // result back to the state machine.
    var server_to_peer = try net.connect(ctx.io, host, peer_address.port, 0);
    defer server_to_peer.close(ctx.io);
    var peer_side = try peer_listener.accept(ctx.io);
    defer peer_side.close(ctx.io);

    {
        const connect_response = try server.connectResult(connection_id, 0, true);
        defer gpa.free(connect_response);
        try net.writeStunFrame(ctx.io, control_server, connect_response);
    }
    const connect_success = try net.readStunFrame(ctx.io, &control_client, &client_buffer);
    const connect_result = try turn.parseConnectResponse(gpa, connect_success, auth.key[0..]);
    try ctx.stdout.print(
        "response: CONNECTION-ID {d}, peer :{d}, MI ok\n",
        .{ connect_result.connection_id, connect_result.peer.?.port },
    );

    // --- 3. ConnectionBind on a second connection ------------------------
    var data_client = try net.connect(ctx.io, host, control_port, 0);
    defer data_client.close(ctx.io);
    var data_server = try control_listener.accept(ctx.io);
    defer data_server.close(ctx.io);
    const data_from = toStunAddress(data_server.socket.address);

    const bind = try turn.buildConnectionBindRequest(gpa, tid(3), connection_id, auth);
    defer gpa.free(bind);
    try net.writeStunFrame(ctx.io, data_client, bind);

    const bind_message = try net.readStunFrame(ctx.io, &data_server, &server_buffer);
    var bound_peer: stun.SocketAddress = undefined;
    {
        var reply = try server.handle(bind_message, data_from, 0, offer);
        defer reply.deinit(gpa);
        const bound = reply.bound_connection orelse return error.NoBinding;
        bound_peer = bound.peer;
        try net.writeStunFrame(ctx.io, data_server, reply.response.?);
    }
    const bind_success = try net.readStunFrame(ctx.io, &data_client, &client_buffer);
    try turn.expectSuccess(gpa, bind_success, stun.method.connection_bind, auth.key[0..]);
    try ctx.stdout.print(
        "bind    : data connection :{d} <-> peer :{d}, id {d}\n",
        .{ data_from.port, bound_peer.port, connection_id },
    );

    // --- 4. Raw bytes in both directions ---------------------------------
    const request_payload = "ping over TURN-TCP";
    try net.writeAll(ctx.io, data_client, request_payload);
    var relay_buffer: [64]u8 = undefined;
    try net.readExact(ctx.io, &data_server, relay_buffer[0..request_payload.len]);
    try net.writeAll(ctx.io, server_to_peer, relay_buffer[0..request_payload.len]);

    var peer_buffer: [64]u8 = undefined;
    try net.readExact(ctx.io, &peer_side, peer_buffer[0..request_payload.len]);
    try ctx.stdout.print("data    : A -> peer \"{s}\" ({d} B)\n", .{
        peer_buffer[0..request_payload.len],
        request_payload.len,
    });

    const response_payload = "pong from peer!";
    try net.writeAll(ctx.io, peer_side, response_payload);
    try net.readExact(ctx.io, &server_to_peer, peer_buffer[0..response_payload.len]);
    try net.writeAll(ctx.io, data_server, peer_buffer[0..response_payload.len]);
    try net.readExact(ctx.io, &data_client, relay_buffer[0..response_payload.len]);
    try ctx.stdout.print("data    : peer -> A \"{s}\" ({d} B)\n", .{
        relay_buffer[0..response_payload.len],
        response_payload.len,
    });

    try ctx.stdout.print(
        "state   : allocations {d} (tcp), connect requests {d}, bound {d}, failures {d}\n",
        .{
            server.allocations.items.len,
            server.connection_requests,
            server.connections_bound,
            server.connection_failures,
        },
    );
    try ctx.stdout.writeAll(
        "          incoming peers would arrive as ConnectionAttempt indications\n",
    );
}

fn tid(seed: u32) [12]u8 {
    var value: [12]u8 = @splat(0);
    std.mem.writeInt(u32, value[0..4], seed, .big);
    return value;
}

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

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run a TURN TCP allocation over loopback: Allocate with
        \\REQUESTED-TRANSPORT=6, Connect, ConnectionBind and raw data.
        \\
        \\Usage:
        \\  rtc-zig run ch07/27_turn_tcp [options]
        \\
        \\Options:
        \\  --host <ip>   Bind and connect address (default 127.0.0.1)
        \\
    );
}

test "RFC 6062 connect timeout is 30 seconds" {
    try std.testing.expectEqual(@as(i64, 30 * std.time.ns_per_s), turn_server.connection_timeout_ns);
}
