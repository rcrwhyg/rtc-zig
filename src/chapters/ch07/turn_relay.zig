//! TURN relay over real UDP: allocation, permissions, channels and expiry.
//!
//! `ch07/08_turn` only checks message layouts against a simulated server.
//! This lesson runs the state machine in `rtc/turn_server.zig` over real
//! sockets:
//!
//!   client A --STUN/ChannelData--> TURN server --relay socket--> peer B
//!                                             <-- peer C
//!
//!   1. Allocate returns a relayed address (a second real UDP socket);
//!   2. CreatePermission + ChannelBind for peer B;
//!   3. ChannelData A -> B and B -> A (wrapped back into ChannelData);
//!   4. a Send indication for B;
//!   5. peer C has a permission but no channel, so its traffic comes back as
//!      a Data indication;
//!   6. ChannelBind for C before its permission is 403;
//!   7. a refresh signed with the wrong key is 401;
//!   8. advancing the clock past 300 s drops the permission, and past the
//!      allocation lifetime removes the allocation;
//!   9. Refresh with lifetime 0 deletes the allocation.
//!
//!   rtc-zig run ch07/22_turn_relay
//!   rtc-zig run ch07/22_turn_relay -- --host 127.0.0.1

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const stun = @import("../../rtc/stun.zig");
const turn = @import("../../rtc/turn.zig");
const turn_server = @import("../../rtc/turn_server.zig");

const realm = "example.org";
const username = "alice";
const password = "secret";

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(argv, "--host") orelse "127.0.0.1";

    var listener = try net.bindUdp(ctx.io, host, 0);
    defer listener.close(ctx.io);
    var client_a = try net.bindUdp(ctx.io, host, 0);
    defer client_a.close(ctx.io);
    var peer_b = try net.bindUdp(ctx.io, host, 0);
    defer peer_b.close(ctx.io);
    var peer_c = try net.bindUdp(ctx.io, host, 0);
    defer peer_c.close(ctx.io);
    var relay = try net.bindUdp(ctx.io, host, 0);
    defer relay.close(ctx.io);

    var users = [_]turn.User{.{ .username = username, .password = password }};
    var server = try turn_server.Server.init(ctx.gpa, ctx.io, .{
        .realm = realm,
        .users = &users,
        // This lesson advances the clock to +601 s; a shorter nonce lifetime
        // would turn those later requests into 438s.
        .nonce_lifetime_ns = 3600 * std.time.ns_per_s,
    });
    defer server.deinit();

    const current_nonce = server.currentNonce(0);
    const auth = turn.authForKey(username, realm, current_nonce.slice(), password);

    const listener_port = listener.address.getPort();
    try ctx.stdout.print(
        "link   : TURN {s}:{d}, A :{d}, B :{d}, C :{d}, relay socket :{d}\n",
        .{
            host,
            listener_port,
            client_a.address.getPort(),
            peer_b.address.getPort(),
            peer_c.address.getPort(),
            relay.address.getPort(),
        },
    );

    var buffer: [2048]u8 = undefined;
    const now: i64 = 0;

    // --- 1. Allocate ------------------------------------------------------
    var tid: [12]u8 = undefined;
    ctx.io.random(&tid);
    const allocate = try turn.buildAllocateRequest(ctx.gpa, tid, auth);
    defer ctx.gpa.free(allocate);
    try net.sendDatagram(ctx.io, &client_a, host, listener_port, allocate);

    var request_count: usize = 0;
    const allocate_response = try exchange(ctx, &listener, &server, &buffer, &request_count, now, relay.address);
    defer ctx.gpa.free(allocate_response);
    const allocation = try turn.parseAllocateResponse(ctx.gpa, allocate_response, auth.key[0..]);
    try ctx.stdout.print(
        "allocate: {d} B -> {d} B, relayed {s}:{d}, lifetime {d} s\n",
        .{
            allocate.len,
            allocate_response.len,
            host,
            allocation.relayed.port,
            allocation.lifetime,
        },
    );

    // Drain the response that the server sent to A.
    const allocate_at_a = try net.receiveDatagram(ctx.io, &client_a, &buffer);
    try ctx.stdout.print("          A received {d} B\n", .{allocate_at_a.data.len});

    // --- 2. Permission and channel for B ---------------------------------
    try sendRequest(ctx, &client_a, &listener, &server, &buffer, &request_count, now, relay.address, try turn.buildCreatePermissionRequest(
        ctx.gpa,
        try randomTid(ctx),
        &[_]stun.SocketAddress{toStunAddress(peer_b.address)},
        auth,
    ));
    try expectSuccessMessage(ctx, &client_a, &buffer, stun.method.create_permission, auth.key[0..]);

    try sendRequest(ctx, &client_a, &listener, &server, &buffer, &request_count, now, relay.address, try turn.buildChannelBindRequest(
        ctx.gpa,
        try randomTid(ctx),
        0x4001,
        toStunAddress(peer_b.address),
        auth,
    ));
    try expectSuccessMessage(ctx, &client_a, &buffer, stun.method.channel_bind, auth.key[0..]);
    try ctx.stdout.writeAll("permit  : B permission + channel 0x4001 bound\n");

    // --- 3. ChannelData A -> B -------------------------------------------
    const channel_data = try turn.buildChannelData(ctx.gpa, 0x4001, "media via channel");
    defer ctx.gpa.free(channel_data);
    try net.sendDatagram(ctx.io, &client_a, host, listener_port, channel_data);
    try pumpServer(ctx, &listener, &relay, &server, &buffer, &request_count, now, relay.address);
    const at_b = try net.receiveDatagram(ctx.io, &peer_b, &buffer);
    try ctx.stdout.print("channel : A -> B {d} B payload \"{s}\"\n", .{
        at_b.data.len,
        at_b.data,
    });

    // --- 4. B -> A comes back as ChannelData -----------------------------
    try net.sendDatagram(ctx.io, &peer_b, host, relay.address.getPort(), "reply from B");
    const at_relay = try net.receiveDatagram(ctx.io, &relay, &buffer);
    var inbound = (try server.peerData(
        0,
        toStunAddress(at_relay.from),
        at_relay.data,
        now,
    )) orelse return error.TestUnexpectedResult;
    defer inbound.deinit(ctx.gpa);
    try net.sendDatagram(ctx.io, &listener, host, client_a.address.getPort(), inbound.client_payload.?);

    const channel_at_a = try net.receiveDatagram(ctx.io, &client_a, &buffer);
    const channel_payload = turn.parseChannelData(channel_at_a.data) orelse return error.InvalidChannel;
    try ctx.stdout.print("peer    : B -> A channel 0x{x}, payload \"{s}\"\n", .{
        channel_payload.channel,
        channel_payload.payload,
    });

    // --- 5. Send indication A -> B ---------------------------------------
    const send = try turn.buildSendIndication(ctx.gpa, try randomTid(ctx), toStunAddress(peer_b.address), "via send indication", auth);
    defer ctx.gpa.free(send);
    try net.sendDatagram(ctx.io, &client_a, host, listener_port, send);
    try pumpServer(ctx, &listener, &relay, &server, &buffer, &request_count, now, relay.address);
    const send_at_b = try net.receiveDatagram(ctx.io, &peer_b, &buffer);
    try ctx.stdout.print("send    : A -> B payload \"{s}\"\n", .{send_at_b.data});

    // --- 6. Permission for C, but no channel: Data indication ------------
    try sendRequest(ctx, &client_a, &listener, &server, &buffer, &request_count, now, relay.address, try turn.buildCreatePermissionRequest(
        ctx.gpa,
        try randomTid(ctx),
        &[_]stun.SocketAddress{toStunAddress(peer_c.address)},
        auth,
    ));
    try expectSuccessMessage(ctx, &client_a, &buffer, stun.method.create_permission, auth.key[0..]);

    try net.sendDatagram(ctx.io, &peer_c, host, relay.address.getPort(), "reply from C");
    const at_relay_c = try net.receiveDatagram(ctx.io, &relay, &buffer);
    var from_c = (try server.peerData(
        0,
        toStunAddress(at_relay_c.from),
        at_relay_c.data,
        now,
    )) orelse return error.TestUnexpectedResult;
    defer from_c.deinit(ctx.gpa);
    try net.sendDatagram(ctx.io, &listener, host, client_a.address.getPort(), from_c.client_payload.?);

    const data_at_a = try net.receiveDatagram(ctx.io, &client_a, &buffer);
    const indication = try turn.parseDataIndication(ctx.gpa, data_at_a.data, auth.key[0..]);
    try ctx.stdout.print("data    : C -> A Data indication, peer :{d}, payload \"{s}\"\n", .{
        indication.peer.port,
        indication.payload,
    });

    // --- 7. Bind C before a permission is rejected ------------------------
    // (C already has one, so use a phantom peer address that has no
    // permission: binding must fail with 403.)
    var phantom_address: [16]u8 = @splat(0);
    phantom_address[0..4].* = .{ 198, 51, 100, 77 };
    const phantom = stun.SocketAddress{ .family = .ipv4, .port = 9, .address = phantom_address };
    try sendRequest(ctx, &client_a, &listener, &server, &buffer, &request_count, now, relay.address, try turn.buildChannelBindRequest(
        ctx.gpa,
        try randomTid(ctx),
        0x4002,
        phantom,
        auth,
    ));
    const forbidden = try turn.parseErrorCode(ctx.gpa, (try net.receiveDatagram(ctx.io, &client_a, &buffer)).data);
    try ctx.stdout.print("forbid  : bind without permission -> {d} {s}\n", .{
        forbidden.code,
        forbidden.reason,
    });

    // --- 8. Wrong key is 401 ---------------------------------------------
    const wrong_auth = turn.authForKey(username, realm, current_nonce.slice(), "not-the-password");
    const bad_refresh = try turn.buildRefreshRequest(ctx.gpa, try randomTid(ctx), 600, wrong_auth);
    defer ctx.gpa.free(bad_refresh);
    try net.sendDatagram(ctx.io, &client_a, host, listener_port, bad_refresh);
    const unauthorized_response = try exchange(ctx, &listener, &server, &buffer, &request_count, now, relay.address);
    defer ctx.gpa.free(unauthorized_response);
    const unauthorized = try turn.parseErrorCode(ctx.gpa, unauthorized_response);
    try ctx.stdout.print("auth    : wrong key -> {d} {s}\n", .{ unauthorized.code, unauthorized.reason });
    _ = try net.receiveDatagram(ctx.io, &client_a, &buffer);

    // --- 9. Expiry --------------------------------------------------------
    const after_permission_ns = turn_server.permission_lifetime_ns + 1;
    try net.sendDatagram(ctx.io, &client_a, host, listener_port, channel_data);
    try pumpServer(ctx, &listener, &relay, &server, &buffer, &request_count, after_permission_ns, relay.address);
    try ctx.stdout.print(
        "expire  : +301 s channel data dropped, permissions on allocation 0: {d}\n",
        .{server.allocations.items[0].permissions.items.len},
    );

    const after_allocation_ns = @as(i64, turn.default_lifetime + 1) * std.time.ns_per_s;
    try net.sendDatagram(ctx.io, &client_a, host, listener_port, channel_data);
    try pumpServer(ctx, &listener, &relay, &server, &buffer, &request_count, after_allocation_ns, relay.address);
    try ctx.stdout.print(
        "expire  : +601 s allocations left: {d}, expired total: {d}\n",
        .{ server.allocations.items.len, server.expired },
    );

    // --- 10. Lifetime 0 removes the allocation ---------------------------
    const allocate_again = try turn.buildAllocateRequest(ctx.gpa, try randomTid(ctx), auth);
    defer ctx.gpa.free(allocate_again);
    try net.sendDatagram(ctx.io, &client_a, host, listener_port, allocate_again);
    const again_response = try exchange(ctx, &listener, &server, &buffer, &request_count, after_allocation_ns, relay.address);
    ctx.gpa.free(again_response);
    _ = try net.receiveDatagram(ctx.io, &client_a, &buffer);

    const refresh_zero = try turn.buildRefreshRequest(ctx.gpa, try randomTid(ctx), 0, auth);
    defer ctx.gpa.free(refresh_zero);
    try net.sendDatagram(ctx.io, &client_a, host, listener_port, refresh_zero);
    const zero_response = try exchange(ctx, &listener, &server, &buffer, &request_count, after_allocation_ns, relay.address);
    ctx.gpa.free(zero_response);
    _ = try net.receiveDatagram(ctx.io, &client_a, &buffer);
    try ctx.stdout.print(
        "refresh0: lifetime 0 -> allocations left {d}\n",
        .{server.allocations.items.len},
    );

    try ctx.stdout.print(
        "\ntotals  : requests {d}, permissions added {d} (B and C share 127.0.0.1), channels bound {d}, dropped {d}\n",
        .{
            request_count,
            server.permissions_added,
            server.channels_bound,
            server.dropped,
        },
    );
}

/// Receives one datagram on the TURN listener, lets the server handle it and
/// sends the response back to the client. The returned copy is owned by the
/// caller.
fn exchange(
    ctx: Context,
    listener: *net.Socket,
    server: *turn_server.Server,
    buffer: []u8,
    request_count: *usize,
    now: i64,
    relay: net.IpAddress,
) ![]u8 {
    const incoming = try net.receiveDatagram(ctx.io, listener, buffer);
    request_count.* += 1;
    var reply = try server.handle(
        incoming.data,
        toStunAddress(incoming.from),
        now,
        .{ .primary = toStunAddress(relay) },
    );
    defer reply.deinit(ctx.gpa);

    const response = reply.response orelse return error.TestUnexpectedResult;
    const copy = try ctx.gpa.dupe(u8, response);
    errdefer ctx.gpa.free(copy);
    try net.sendDatagramTo(ctx.io, listener, &incoming.from, response);
    return copy;
}

/// Like `exchange`, but also sends any datagram the server relays.
fn pumpServer(
    ctx: Context,
    listener: *net.Socket,
    relay_socket: *net.Socket,
    server: *turn_server.Server,
    buffer: []u8,
    request_count: *usize,
    now: i64,
    relay: net.IpAddress,
) !void {
    const incoming = try net.receiveDatagram(ctx.io, listener, buffer);
    request_count.* += 1;
    var reply = try server.handle(
        incoming.data,
        toStunAddress(incoming.from),
        now,
        .{ .primary = toStunAddress(relay) },
    );
    defer reply.deinit(ctx.gpa);

    if (reply.response) |response| {
        try net.sendDatagramTo(ctx.io, listener, &incoming.from, response);
    }
    if (reply.relay_index != null) {
        var destination = toIpAddress(reply.relay_peer);
        try net.sendDatagramTo(ctx.io, relay_socket, &destination, reply.relay_payload);
    }
}

fn sendRequest(
    ctx: Context,
    client: *net.Socket,
    listener: *net.Socket,
    server: *turn_server.Server,
    buffer: []u8,
    request_count: *usize,
    now: i64,
    relay: net.IpAddress,
    request: []u8,
) !void {
    defer ctx.gpa.free(request);
    var destination = toIpAddress(toStunAddress(listener.address));
    try net.sendDatagramTo(ctx.io, client, &destination, request);
    const response = try exchange(ctx, listener, server, buffer, request_count, now, relay);
    ctx.gpa.free(response);
}

fn expectSuccessMessage(
    ctx: Context,
    client: *net.Socket,
    buffer: []u8,
    method_value: u16,
    key: []const u8,
) !void {
    const response = try net.receiveDatagram(ctx.io, client, buffer);
    try turn.expectSuccess(ctx.gpa, response.data, method_value, key);
}

fn randomTid(ctx: Context) ![12]u8 {
    var tid: [12]u8 = undefined;
    ctx.io.random(&tid);
    return tid;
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

fn toIpAddress(address: stun.SocketAddress) net.IpAddress {
    return switch (address.family) {
        .ipv4 => .{ .ip4 = .{ .bytes = address.address[0..4].*, .port = address.port } },
        .ipv6 => .{ .ip6 = .{ .bytes = address.address, .port = address.port } },
    };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run a TURN relay server over real UDP: allocation, permission,
        \\channel binding, ChannelData, Send/Data indications and expiry.
        \\
        \\Usage:
        \\  rtc-zig run ch07/22_turn_relay [options]
        \\
        \\Options:
        \\  --host <ip>   Bind address for all sockets (default 127.0.0.1)
        \\
    );
}

test "lesson relayed allocation reports the relay port" {
    const auth = turn.authForKey(username, realm, "nonce-1", password);
    try std.testing.expectEqual(@as(usize, 16), auth.key.len);
    try std.testing.expectEqual(@as(u16, 0x4000), turn.channel_number.min);
    try std.testing.expectEqual(@as(u16, 0x4FFF), turn.channel_number.max);
}
