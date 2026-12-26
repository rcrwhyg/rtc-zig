//! TURN allocation and data flow (TOC ch07 / 7.3).
//!
//! Runs one allocation against a simulated TURN server: Allocate, Refresh,
//! CreatePermission, ChannelBind, ChannelData, and the Send/Data indication
//! path. Every request and response uses the long-term MD5 key with
//! MESSAGE-INTEGRITY and FINGERPRINT. No socket is used.
//!
//!   rtc-zig run ch07/08_turn

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const stun = @import("../../rtc/stun.zig");
const turn = @import("../../rtc/turn.zig");
const hex = @import("../../common/hex.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;
    const auth = turn.authForKey("alice", "example.org", "nonce-1", "secret");
    const relayed = ipv4(.{ 198, 51, 100, 9 }, 49152);
    const peer = ipv4(.{ 203, 0, 113, 7 }, 3478);

    try ctx.stdout.writeAll("long-term key : ");
    try writeHexLine(ctx.stdout, &auth.key);

    // --- Allocate ---------------------------------------------------------
    const allocate_transaction = [12]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const allocate = try turn.buildAllocateRequest(gpa, allocate_transaction, auth);
    defer gpa.free(allocate);

    try ctx.stdout.print("Allocate request : {d} B, integrity {s}\n", .{
        allocate.len,
        if (stun.verifyIntegrity(allocate, &auth.key)) "ok" else "bad",
    });

    var address_buffer: [20]u8 = undefined;
    const relayed_value = stun.writeAddressValue(relayed, allocate_transaction, true, &address_buffer);
    var lifetime_buffer: [4]u8 = undefined;
    std.mem.writeInt(u32, &lifetime_buffer, 600, .big);
    const allocate_attributes = [_]stun.AttributeInput{
        .{ .kind = turn.attribute_kind.xor_relayed_address, .value = relayed_value },
        .{ .kind = turn.attribute_kind.lifetime, .value = &lifetime_buffer },
    };
    const allocate_response = try turn.buildSuccessResponse(
        gpa,
        stun.method.allocate,
        allocate_transaction,
        &allocate_attributes,
        auth,
    );
    defer gpa.free(allocate_response);

    const allocation = try turn.parseAllocateResponse(gpa, allocate_response, &auth.key);
    try ctx.stdout.print("Allocate response: {d} B, relayed ", .{allocate_response.len});
    try writeAddress(ctx.stdout, allocation.relayed);
    try ctx.stdout.print(", lifetime {d} s\n", .{allocation.lifetime});

    // --- Refresh ----------------------------------------------------------
    const refresh_transaction = [12]u8{ 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    const refresh = try turn.buildRefreshRequest(gpa, refresh_transaction, 300, auth);
    defer gpa.free(refresh);
    const refresh_response = try turn.buildSuccessResponse(
        gpa,
        stun.method.refresh,
        refresh_transaction,
        &[_]stun.AttributeInput{},
        auth,
    );
    defer gpa.free(refresh_response);
    try turn.expectSuccess(gpa, refresh_response, stun.method.refresh, &auth.key);

    try ctx.stdout.print("Refresh          : {d} B request, {d} B response, lifetime 300 s\n", .{
        refresh.len,
        refresh_response.len,
    });

    // --- CreatePermission -------------------------------------------------
    const peers = [_]stun.SocketAddress{ peer, ipv4(.{ 203, 0, 113, 8 }, 3478) };
    const permission_transaction = [12]u8{ 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3 };
    const permission = try turn.buildCreatePermissionRequest(gpa, permission_transaction, &peers, auth);
    defer gpa.free(permission);
    const permission_response = try turn.buildSuccessResponse(
        gpa,
        stun.method.create_permission,
        permission_transaction,
        &[_]stun.AttributeInput{},
        auth,
    );
    defer gpa.free(permission_response);
    try turn.expectSuccess(gpa, permission_response, stun.method.create_permission, &auth.key);

    try ctx.stdout.print("CreatePermission : {d} B request for {d} peers\n", .{
        permission.len,
        peers.len,
    });

    // --- ChannelBind and ChannelData --------------------------------------
    const bind_transaction = [12]u8{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4 };
    const bind = try turn.buildChannelBindRequest(gpa, bind_transaction, 0x4001, peer, auth);
    defer gpa.free(bind);
    const bind_response = try turn.buildSuccessResponse(
        gpa,
        stun.method.channel_bind,
        bind_transaction,
        &[_]stun.AttributeInput{},
        auth,
    );
    defer gpa.free(bind_response);
    try turn.expectSuccess(gpa, bind_response, stun.method.channel_bind, &auth.key);

    const channel_message = try turn.buildChannelData(gpa, 0x4001, "hello turn");
    defer gpa.free(channel_message);
    const channel_payload = turn.parseChannelData(channel_message).?;

    try ctx.stdout.print("ChannelBind      : {d} B, channel 0x{x:0>4} -> peer\n", .{ bind.len, 0x4001 });
    try ctx.stdout.print("ChannelData      : {d} B for {d} payload bytes (padded)\n", .{
        channel_message.len,
        channel_payload.payload.len,
    });
    try ctx.stdout.writeAll("  payload: ");
    try ctx.stdout.writeAll(channel_payload.payload);
    try ctx.stdout.writeByte('\n');

    // --- Send / Data indications -----------------------------------------
    const send_transaction = [12]u8{ 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5 };
    const send = try turn.buildSendIndication(gpa, send_transaction, peer, "ping", auth);
    defer gpa.free(send);

    const data_transaction = [12]u8{ 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 6 };
    const data_message = try turn.buildDataIndication(gpa, data_transaction, peer, "pong", auth);
    defer gpa.free(data_message);
    const data = try turn.parseDataIndication(gpa, data_message, &auth.key);

    try ctx.stdout.print("Send indication  : {d} B (\"ping\")\n", .{send.len});
    try ctx.stdout.print("Data indication  : {d} B, peer ", .{data_message.len});
    try writeAddress(ctx.stdout, data.peer);
    try ctx.stdout.print(", payload \"{s}\"\n", .{data.payload});

    // --- Integrity failure ------------------------------------------------
    const outcome = if (turn.parseAllocateResponse(gpa, allocate_response, "wrong-key")) |_| blk: {
        break :blk "accepted";
    } else |err| @errorName(err);
    try ctx.stdout.print("Wrong key        : {s}\n", .{outcome});

    try ctx.stdout.writeAll("\nAllocate request hex:\n");
    try hex.write(ctx.stdout, allocate, .{ .style = .xxd, .width = 16 });
    try ctx.stdout.writeAll("ChannelData hex:\n");
    try hex.write(ctx.stdout, channel_message, .{ .style = .xxd, .width = 16 });
}

fn writeHexLine(writer: *std.Io.Writer, data: []const u8) !void {
    var buffer: [128]u8 = undefined;
    if (data.len * 2 > buffer.len) return error.NoSpaceLeft;
    const encoded = buffer[0 .. data.len * 2];
    try hex.encodeInto(encoded, data, .lower);
    try writer.writeAll(encoded);
    try writer.writeByte('\n');
}

fn writeAddress(writer: *std.Io.Writer, address: stun.SocketAddress) !void {
    try writer.print("{d}.{d}.{d}.{d}:{d}", .{
        address.address[0],
        address.address[1],
        address.address[2],
        address.address[3],
        address.port,
    });
}

fn ipv4(bytes: [4]u8, port: u16) stun.SocketAddress {
    var address: [16]u8 = @splat(0);
    @memcpy(address[0..4], &bytes);
    return .{ .family = .ipv4, .port = port, .address = address };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run a TURN allocation against a simulated server: Allocate, Refresh,
        \\CreatePermission, ChannelBind, ChannelData and indications.
        \\
        \\Usage:
        \\  rtc-zig run ch07/08_turn
        \\
    );
}
