//! TURN authentication, per-user quotas and port reservations.
//!
//! This lesson drives the state machine directly (no sockets) so the clock and
//! the relay ports are fully under control:
//!
//!   1. a Refresh without credentials gets 401 with REALM and a 24-character
//!      NONCE;
//!   2. an Allocate signed with an expired nonce gets 438 with a fresh nonce,
//!      and the retry succeeds;
//!   3. alice and bob hold independent allocations on different 5-tuples;
//!   4. bob cannot refresh alice's allocation (441) and cannot exceed his
//!      one-allocation quota (486);
//!   5. alice asks for EVEN-PORT with R=1, gets an even relay port plus a
//!      RESERVATION-TOKEN, and carol consumes the token to get port N+1;
//!   6. an unsupported REQUESTED-TRANSPORT value gets 442.
//!
//!   rtc-zig run ch07/26_turn_auth

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const stun = @import("../../rtc/stun.zig");
const turn = @import("../../rtc/turn.zig");
const turn_server = @import("../../rtc/turn_server.zig");

const realm = "example.org";
const alice_user = "alice";
const alice_password = "alice-secret";
const bob_user = "bob";
const bob_password = "bob-secret";
const carol_user = "carol";
const carol_password = "carol-secret";

const users = [_]turn.User{
    .{ .username = alice_user, .password = alice_password, .max_allocations = 2 },
    .{ .username = bob_user, .password = bob_password, .max_allocations = 1 },
    .{ .username = carol_user, .password = carol_password, .max_allocations = 2 },
};

/// Fixed secret so the lesson output (including reservation tokens) is stable.
const lesson_secret: [32]u8 = @splat(0x5a);

pub fn run(ctx: Context) !void {
    if (args.flag(ctx.args, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;
    var server = turn_server.Server.initWithSecret(
        gpa,
        .{
            .realm = realm,
            .users = &users,
            .nonce_lifetime_ns = 10 * std.time.ns_per_min,
        },
        lesson_secret,
    );
    defer server.deinit();

    const alice_client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const bob_client = ipv4(.{ 127, 0, 0, 1 }, 40001);
    const third_client = ipv4(.{ 127, 0, 0, 1 }, 40002);
    const even_client = ipv4(.{ 127, 0, 0, 1 }, 40010);
    const token_client = ipv4(.{ 127, 0, 0, 1 }, 40011);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);
    const even_relay = ipv4(.{ 127, 0, 0, 1 }, 50010);
    const reserved_relay = ipv4(.{ 127, 0, 0, 1 }, 50011);
    const offer = turn_server.RelayOffer{ .primary = relay };

    try ctx.stdout.writeAll("\n");

    // --- 1. No credentials: 401 with REALM and NONCE ----------------------
    const unauthenticated = try turn.buildRefreshRequest(gpa, tid(1), 600, null);
    defer gpa.free(unauthenticated);
    const challenge = try collect(ctx, &server, unauthenticated, alice_client, 0, offer);
    defer gpa.free(challenge);
    const challenge_code = try turn.parseErrorCode(gpa, challenge);
    var challenge_message = try stun.parse(gpa, challenge);
    defer challenge_message.deinit(gpa);
    const offered_nonce = challenge_message.attribute(stun.attribute_kind.nonce) orelse &[_]u8{};
    try ctx.stdout.print("challenge: {d} {s}, realm {s}, nonce {d} chars\n", .{
        challenge_code.code,
        challenge_code.reason,
        realm,
        offered_nonce.len,
    });

    // --- 2. Expired nonce: 438, then a successful retry -------------------
    const old_nonce = server.currentNonce(0);
    const old_auth = turn.authForKey(alice_user, realm, old_nonce.slice(), alice_password);
    const late_ns = server.options.nonce_lifetime_ns + std.time.ns_per_s;

    const late_allocate = try turn.buildAllocateRequest(gpa, tid(2), old_auth);
    defer gpa.free(late_allocate);
    const stale = try collect(ctx, &server, late_allocate, alice_client, late_ns, offer);
    defer gpa.free(stale);
    const stale_code = try turn.parseErrorCode(gpa, stale);
    var stale_message = try stun.parse(gpa, stale);
    defer stale_message.deinit(gpa);
    const fresh_nonce_value = stale_message.attribute(stun.attribute_kind.nonce) orelse
        return error.InvalidAttribute;
    try ctx.stdout.print("stale    : {d} {s}, new nonce differs: {s}\n", .{
        stale_code.code,
        stale_code.reason,
        yesNo(!std.mem.eql(u8, fresh_nonce_value, old_nonce.slice())),
    });

    const alice_auth = turn.authForKey(alice_user, realm, fresh_nonce_value, alice_password);
    const alice_allocate = try turn.buildAllocateRequest(gpa, tid(3), alice_auth);
    defer gpa.free(alice_allocate);
    const alice_response = try collect(ctx, &server, alice_allocate, alice_client, late_ns, offer);
    defer gpa.free(alice_response);
    const alice_allocation = try turn.parseAllocateResponse(gpa, alice_response, alice_auth.key[0..]);
    try ctx.stdout.print("alice    : allocate ok, relay port {d}, lifetime {d} s\n", .{
        alice_allocation.relayed.port,
        alice_allocation.lifetime,
    });

    // --- 3. A second user gets an independent allocation ------------------
    const bob_nonce = server.currentNonce(late_ns);
    const bob_auth = turn.authForKey(bob_user, realm, bob_nonce.slice(), bob_password);
    const bob_allocate = try turn.buildAllocateRequest(gpa, tid(4), bob_auth);
    defer gpa.free(bob_allocate);
    const bob_response = try collect(ctx, &server, bob_allocate, bob_client, late_ns, .{
        .primary = ipv4(.{ 127, 0, 0, 1 }, 50002),
    });
    defer gpa.free(bob_response);
    const bob_allocation = try turn.parseAllocateResponse(gpa, bob_response, bob_auth.key[0..]);
    try ctx.stdout.print("bob      : allocate ok, relay port {d}, allocations now {d}\n", .{
        bob_allocation.relayed.port,
        server.allocations.items.len,
    });

    // --- 4. 441 and 486 --------------------------------------------------
    const hijack = try turn.buildRefreshRequest(gpa, tid(5), 600, bob_auth);
    defer gpa.free(hijack);
    const hijack_response = try collect(ctx, &server, hijack, alice_client, late_ns, offer);
    defer gpa.free(hijack_response);
    const hijack_code = try turn.parseErrorCode(gpa, hijack_response);
    try ctx.stdout.print("hijack   : bob on alice's 5-tuple -> {d} {s}\n", .{
        hijack_code.code,
        hijack_code.reason,
    });

    const bob_extra = try turn.buildAllocateRequest(gpa, tid(6), bob_auth);
    defer gpa.free(bob_extra);
    const bob_extra_response = try collect(ctx, &server, bob_extra, third_client, late_ns, .{
        .primary = ipv4(.{ 127, 0, 0, 1 }, 50003),
    });
    defer gpa.free(bob_extra_response);
    const bob_extra_code = try turn.parseErrorCode(gpa, bob_extra_response);
    try ctx.stdout.print("quota    : bob's second allocation -> {d} {s}\n", .{
        bob_extra_code.code,
        bob_extra_code.reason,
    });

    // --- 5. EVEN-PORT with R=1, then the reserved port --------------------
    const even_nonce = server.currentNonce(late_ns);
    const even_auth = turn.authForKey(alice_user, realm, even_nonce.slice(), alice_password);
    const even_request = try turn.buildAllocateRequestWith(gpa, tid(7), even_auth, .{
        .even_port = true,
    });
    defer gpa.free(even_request);
    const even_response = try collect(ctx, &server, even_request, even_client, late_ns, .{
        .primary = even_relay,
        .reserved = reserved_relay,
    });
    defer gpa.free(even_response);
    const even_allocation = try turn.parseAllocateResponse(gpa, even_response, even_auth.key[0..]);
    const token = even_allocation.reservation_token orelse return error.InvalidAttribute;

    try ctx.stdout.writeAll("even-port: R=1 -> relay port 50010, token ");
    try writeHex(ctx, token[0..]);
    try ctx.stdout.writeByte('\n');

    const carol_nonce = server.currentNonce(late_ns);
    const carol_auth = turn.authForKey(carol_user, realm, carol_nonce.slice(), carol_password);
    const token_request = try turn.buildAllocateRequestWith(gpa, tid(8), carol_auth, .{
        .reservation_token = token,
    });
    defer gpa.free(token_request);
    const token_response = try collect(ctx, &server, token_request, token_client, late_ns, .{
        .primary = ipv4(.{ 127, 0, 0, 1 }, 50020),
    });
    defer gpa.free(token_response);
    const token_allocation = try turn.parseAllocateResponse(gpa, token_response, carol_auth.key[0..]);
    try ctx.stdout.print("reserved : token consumed -> relay port {d}\n", .{
        token_allocation.relayed.port,
    });

    // --- 6. Unsupported transport ----------------------------------------
    const unsupported = try turn.buildAllocateRequestWith(gpa, tid(9), bob_auth, .{
        .transport_protocol = 132,
    });
    defer gpa.free(unsupported);
    const unsupported_response = try collect(ctx, &server, unsupported, third_client, late_ns, offer);
    defer gpa.free(unsupported_response);
    const unsupported_code = try turn.parseErrorCode(gpa, unsupported_response);
    try ctx.stdout.print("transport: protocol 132 -> {d} {s}\n", .{
        unsupported_code.code,
        unsupported_code.reason,
    });

    try ctx.stdout.print(
        "\ntotals   : allocations {d}, unauthorized {d}, stale {d}, wrong credentials {d}, quota {d}\n",
        .{
            server.allocations.items.len,
            server.unauthorized_requests,
            server.stale_nonces,
            server.wrong_credentials_requests,
            server.quota_rejections,
        },
    );
}

fn collect(
    ctx: Context,
    server: *turn_server.Server,
    request: []const u8,
    from: stun.SocketAddress,
    now_ns: i64,
    offer: turn_server.RelayOffer,
) ![]u8 {
    var reply = try server.handle(request, from, now_ns, offer);
    defer reply.deinit(ctx.gpa);
    const response = reply.response orelse return error.NoResponse;
    return ctx.gpa.dupe(u8, response);
}

fn writeHex(ctx: Context, bytes: []const u8) !void {
    for (bytes) |byte| try ctx.stdout.print("{x:0>2}", .{byte});
}

fn tid(seed: u32) [12]u8 {
    var value: [12]u8 = @splat(0);
    std.mem.writeInt(u32, value[0..4], seed, .big);
    return value;
}

fn ipv4(bytes: [4]u8, port: u16) stun.SocketAddress {
    var address: [16]u8 = @splat(0);
    @memcpy(address[0..4], &bytes);
    return .{ .family = .ipv4, .port = port, .address = address };
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Drive TURN authentication: 401/438/441/486, multiple users with
        \\quotas, EVEN-PORT and RESERVATION-TOKEN.
        \\
        \\Usage:
        \\  rtc-zig run ch07/26_turn_auth
        \\
    );
}

test "lesson users fit the quota story" {
    try std.testing.expectEqual(@as(u16, 2), users[0].max_allocations);
    try std.testing.expectEqual(@as(u16, 1), users[1].max_allocations);
}
