//! TURN incoming TCP peer runtime (RFC 6062 section 5.3).
//!
//! Provenance: external-spec (RFC 6062) + project-original socket lesson.
//!
//! A peer connects to the TCP allocation's relay address. After permission is
//! installed, `incomingPeer` creates a pending binding and returns a
//! ConnectionAttempt indication. The client then sends ConnectionBind on a
//! second control-server connection, and raw bytes flow in both directions.
//!
//!   rtc-zig run ch07/32_turn_incoming
//!   rtc-zig run ch07/32_turn_incoming -- --host 127.0.0.1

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

    var control_bind = try net.parseAddress(host, 0);
    var control_listener = try control_bind.listen(ctx.io, .{});
    defer control_listener.deinit(ctx.io);
    var relay_bind = try net.parseAddress(host, 0);
    var relay_listener = try relay_bind.listen(ctx.io, .{});
    defer relay_listener.deinit(ctx.io);

    const control_port = control_listener.socket.address.getPort();
    const relay_address = toStunAddress(relay_listener.socket.address);

    var server = try turn_server.Server.init(gpa, ctx.io, .{ .realm = realm, .users = &users });
    defer server.deinit();
    const nonce = server.currentNonce(0);
    const auth = turn.authForKey(username, realm, nonce.slice(), password);
    const offer = turn_server.RelayOffer{ .primary = relay_address };

    try ctx.stdout.print(
        "link    : TURN control {s}:{d}, TCP relay {s}:{d}\n",
        .{ host, control_port, host, relay_address.port },
    );

    // --- Control connection and TCP allocation ----------------------------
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
    _ = try turn.parseAllocateResponse(gpa, allocate_response, auth.key[0..]);
    try ctx.stdout.print("allocate: TCP relay ready on :{d}\n", .{relay_address.port});

    // --- Peer connects to the relay address -------------------------------
    var peer_client = try net.connect(ctx.io, host, relay_address.port, 0);
    defer peer_client.close(ctx.io);
    var peer_side = try relay_listener.accept(ctx.io);
    defer peer_side.close(ctx.io);
    const peer_address = toStunAddress(peer_side.socket.address);
    try ctx.stdout.print("peer    : connected from :{d}\n", .{peer_address.port});

    const permission = try turn.buildCreatePermissionRequest(gpa, tid(2), &[_]stun.SocketAddress{peer_address}, auth);
    defer gpa.free(permission);
    try net.writeStunFrame(ctx.io, control_client, permission);
    const permission_request = try net.readStunFrame(ctx.io, &control_server, &server_buffer);
    {
        var reply = try server.handle(permission_request, control_from, 0, offer);
        defer reply.deinit(gpa);
        try net.writeStunFrame(ctx.io, control_server, reply.response.?);
    }
    const permission_response = try net.readStunFrame(ctx.io, &control_client, &client_buffer);
    try turn.expectSuccess(gpa, permission_response, stun.method.create_permission, auth.key[0..]);

    // The peer is now allowed; create a pending connection and notify the
    // client over the control connection with ConnectionAttempt.
    const indication = (try server.incomingPeer(control_from, peer_address, 0)) orelse
        return error.IncomingPeerRejected;
    defer gpa.free(indication);
    try net.writeStunFrame(ctx.io, control_server, indication);
    const indication_wire = try net.readStunFrame(ctx.io, &control_client, &client_buffer);
    const event = try turn.parseConnectionAttempt(gpa, indication_wire, auth.key[0..]);
    try ctx.stdout.print(
        "attempt : CONNECTION-ID {d} for peer :{d}\n",
        .{ event.connection_id, event.peer.port },
    );

    // --- ConnectionBind on a second TCP connection ------------------------
    var data_client = try net.connect(ctx.io, host, control_port, 0);
    defer data_client.close(ctx.io);
    var data_server = try control_listener.accept(ctx.io);
    defer data_server.close(ctx.io);
    const data_from = toStunAddress(data_server.socket.address);

    const bind = try turn.buildConnectionBindRequest(gpa, tid(3), event.connection_id, auth);
    defer gpa.free(bind);
    try net.writeStunFrame(ctx.io, data_client, bind);
    const bind_request = try net.readStunFrame(ctx.io, &data_server, &server_buffer);
    {
        var reply = try server.handle(bind_request, data_from, 0, offer);
        defer reply.deinit(gpa);
        if (reply.bound_connection == null) return error.ConnectionNotBound;
        try net.writeStunFrame(ctx.io, data_server, reply.response.?);
    }
    const bind_response = try net.readStunFrame(ctx.io, &data_client, &client_buffer);
    try turn.expectSuccess(gpa, bind_response, stun.method.connection_bind, auth.key[0..]);
    const bound = server.connectionIndex(event.connection_id) orelse return error.ConnectionNotBound;
    try ctx.stdout.print(
        "bind    : data :{d} <-> peer :{d}, state {s}\n",
        .{ data_from.port, peer_address.port, @tagName(server.connections.items[bound].state) },
    );

    // --- Raw bytes through the bound pair ---------------------------------
    var buffer: [64]u8 = undefined;
    const to_peer = "client to incoming peer";
    try net.writeAll(ctx.io, data_client, to_peer);
    try net.readExact(ctx.io, &data_server, buffer[0..to_peer.len]);
    try net.writeAll(ctx.io, peer_side, buffer[0..to_peer.len]);
    try net.readExact(ctx.io, &peer_client, buffer[0..to_peer.len]);
    try ctx.stdout.print("data    : client -> peer \"{s}\"\n", .{buffer[0..to_peer.len]});

    const to_client = "incoming peer to client";
    try net.writeAll(ctx.io, peer_client, to_client);
    try net.readExact(ctx.io, &peer_side, buffer[0..to_client.len]);
    try net.writeAll(ctx.io, data_server, buffer[0..to_client.len]);
    try net.readExact(ctx.io, &data_client, buffer[0..to_client.len]);
    try ctx.stdout.print("data    : peer -> client \"{s}\"\n", .{buffer[0..to_client.len]});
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
        \\Run an incoming TURN-TCP peer over loopback: allocate, peer connect,
        \\CreatePermission, ConnectionAttempt, ConnectionBind and raw bytes.
        \\
        \\Usage:
        \\  rtc-zig run ch07/32_turn_incoming [options]
        \\
        \\Options:
        \\  --host <ip>   Bind and connect address (default 127.0.0.1)
        \\
    );
}
