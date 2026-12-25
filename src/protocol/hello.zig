//! HelloRTC wire protocol.
//!
//! Source of truth: `Common/Protocol/DHelloProtocol.h` and the framing in
//! `Common/Net/DTCPServer.cpp` / `Common/Protocol/DHelloClient.h`.
//!
//! Every TCP message is framed as:
//!
//!     4 bytes  payload length (big-endian, excludes these 4 bytes)
//!     N bytes  payload
//!
//! The first payload byte is always the command. Fields inside a payload are
//! big-endian, with one historical exception: text lengths written by
//! `DGrowBuffer::AddStringA` use host byte order. On x86 that is little-endian.
//! See `doc/rtcbook/hello-protocol.md` before changing any field order.

const std = @import("std");
const builtin = @import("builtin");
const bytes = @import("../common/bytes.zig");
const hex = @import("../common/hex.zig");

/// Byte order used by the reference implementation for text lengths.
pub const host_endian: bytes.Endian = builtin.cpu.arch.endian();

pub const result_success: u8 = 0;
pub const result_fail: u8 = 1;

/// Command bytes shared by client and server.
pub const Command = enum(u8) {
    // Client -> Server
    heartbeat = 0,
    set_name = 1,
    get_info = 2,
    send_text = 3,
    broadcast = 4,

    // Server -> Client
    c_name = 101,
    leave = 102,
    p_msg = 103,
    g_msg = 104,

    _,

    pub fn fromByte(value: u8) ?Command {
        return switch (value) {
            0...4, 101...104 => @fromBackingInt(@intCast(value)),
            else => null,
        };
    }

    pub fn name(self: Command) []const u8 {
        return switch (self) {
            .heartbeat => "heartbeat",
            .set_name => "set_name",
            .get_info => "get_info",
            .send_text => "send_text",
            .broadcast => "broadcast",
            .c_name => "c_name",
            .leave => "leave",
            .p_msg => "p_msg",
            .g_msg => "g_msg",
            _ => "unknown",
        };
    }
};

pub const Result = enum(u8) {
    success = result_success,
    fail = result_fail,
    _,

    pub fn fromByte(value: u8) ?Result {
        return switch (value) {
            result_success, result_fail => @fromBackingInt(@intCast(value)),
            else => null,
        };
    }
};

/// One row of `GETINFO` / `CNAME` data.
pub const ClientInfo = struct {
    id: u32,
    name: []const u8,
};

pub const SendText = struct {
    to_id: u32,
    text: []const u8,
};

pub const Chat = struct {
    from_id: u32,
    text: []const u8,
};

/// Decoded `GETINFO` reply. `clients` borrows the caller-provided storage, so
/// names keep pointing into the input buffer.
pub const GetInfoReply = struct {
    result: Result,
    clients: []const ClientInfo,
};

/// A decoded client-to-server payload. Slices borrow from the input.
pub const ClientMessage = union(enum) {
    heartbeat,
    set_name: []const u8,
    get_info,
    send_text: SendText,
    broadcast: []const u8,
    unknown: u8,
};

/// A decoded server-to-client payload. Slices borrow from the input.
pub const ServerMessage = union(enum) {
    reply: Reply,
    c_name: ClientInfo,
    leave: u32,
    p_msg: Chat,
    g_msg: Chat,
    unknown: u8,

    pub const Reply = struct {
        command: Command,
        result: Result,
    };
};

/// Bytes reserved for the length prefix.
pub const frame_length_bytes: usize = 4;

/// Defensive limit suggested for this project. The reference implementation
/// trusts the peer's length field; we should not.
pub const max_frame_bytes: usize = 64 * 1024;

/// Prefixes `payload` with its big-endian length. Caller owns the result.
pub fn frame(gpa: std.mem.Allocator, payload: []const u8) ![]u8 {
    if (payload.len > max_frame_bytes) return error.FrameTooLarge;
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU32(@intCast(payload.len));
    try writer.writeBytes(payload);
    return writer.finish();
}

/// Reads one length-prefixed payload from `reader`. The returned slice is
/// borrowed from the reader's input.
pub fn readFrame(reader: *bytes.Reader) ![]const u8 {
    const len = try reader.readU32();
    if (len > max_frame_bytes) return error.FrameTooLarge;
    return reader.readSlice(len);
}

/// Parses the command byte without consuming the rest of the payload.
pub fn peekCommand(payload: []const u8) !Command {
    if (payload.len == 0) return error.EmptyPayload;
    return Command.fromByte(payload[0]) orelse error.UnknownCommand;
}

// ---------------------------------------------------------------------------
// Client -> Server encoding
// ---------------------------------------------------------------------------

pub fn encodeHeartbeat(gpa: std.mem.Allocator) ![]u8 {
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(Command.heartbeat));
    return writer.finish();
}

pub fn encodeSetName(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(Command.set_name));
    try writer.writeStringU16(name);
    return writer.finish();
}

pub fn encodeGetInfo(gpa: std.mem.Allocator) ![]u8 {
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(Command.get_info));
    return writer.finish();
}

pub fn encodeSendText(gpa: std.mem.Allocator, to_id: u32, text: []const u8) ![]u8 {
    if (text.len > max_frame_bytes) return error.FrameTooLarge;
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(Command.send_text));
    try writer.writeU32(to_id);
    try writer.writeU32With(@intCast(text.len), host_endian);
    try writer.writeBytes(text);
    return writer.finish();
}

pub fn encodeBroadcast(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len > max_frame_bytes) return error.FrameTooLarge;
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(Command.broadcast));
    try writer.writeU32With(@intCast(text.len), host_endian);
    try writer.writeBytes(text);
    return writer.finish();
}

// ---------------------------------------------------------------------------
// Server -> Client encoding
// ---------------------------------------------------------------------------

pub fn encodeReply(gpa: std.mem.Allocator, command: Command, result: Result) ![]u8 {
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(command));
    try writer.writeU8(@backingInt(result));
    return writer.finish();
}

pub fn encodeGetInfoResponse(gpa: std.mem.Allocator, clients: []const ClientInfo) ![]u8 {
    if (clients.len > std.math.maxInt(u16)) return error.TooManyClients;
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(Command.get_info));
    try writer.writeU8(result_success);
    try writer.writeU16(@intCast(clients.len));
    for (clients) |client| {
        try writer.writeU32(client.id);
        try writer.writeStringU16(client.name);
    }
    return writer.finish();
}

pub fn encodeCName(gpa: std.mem.Allocator, id: u32, name: []const u8) ![]u8 {
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(Command.c_name));
    try writer.writeU32(id);
    try writer.writeStringU16(name);
    return writer.finish();
}

pub fn encodeLeave(gpa: std.mem.Allocator, id: u32) ![]u8 {
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(Command.leave));
    try writer.writeU32(id);
    return writer.finish();
}

pub fn encodePmsg(gpa: std.mem.Allocator, from_id: u32, text: []const u8) ![]u8 {
    return encodeChat(gpa, .p_msg, from_id, text);
}

pub fn encodeGmsg(gpa: std.mem.Allocator, from_id: u32, text: []const u8) ![]u8 {
    return encodeChat(gpa, .g_msg, from_id, text);
}

fn encodeChat(
    gpa: std.mem.Allocator,
    command: Command,
    from_id: u32,
    text: []const u8,
) ![]u8 {
    if (text.len > max_frame_bytes) return error.FrameTooLarge;
    var writer = bytes.Writer.init(gpa, .big);
    defer writer.deinit();
    try writer.writeU8(@backingInt(command));
    try writer.writeU32(from_id);
    try writer.writeU32With(@intCast(text.len), host_endian);
    try writer.writeBytes(text);
    return writer.finish();
}

// ---------------------------------------------------------------------------
// Decoding
// ---------------------------------------------------------------------------

pub fn decodeClient(payload: []const u8) !ClientMessage {
    var reader = bytes.Reader.init(payload, .big);
    const raw_command = try reader.readU8();
    const command = Command.fromByte(raw_command) orelse return .{ .unknown = raw_command };

    return switch (command) {
        .heartbeat => .heartbeat,
        .set_name => .{ .set_name = try reader.readStringU16() },
        .get_info => .get_info,
        .send_text => .{ .send_text = .{
            .to_id = try reader.readU32(),
            .text = try readHostText(&reader),
        } },
        .broadcast => .{ .broadcast = try readHostText(&reader) },
        else => .{ .unknown = raw_command },
    };
}

pub fn decodeServer(payload: []const u8) !ServerMessage {
    var reader = bytes.Reader.init(payload, .big);
    const raw_command = try reader.readU8();
    const command = Command.fromByte(raw_command) orelse return .{ .unknown = raw_command };

    return switch (command) {
        .heartbeat, .set_name, .get_info, .send_text, .broadcast => blk: {
            const raw_result = try reader.readU8();
            break :blk .{ .reply = .{
                .command = command,
                .result = Result.fromByte(raw_result) orelse .fail,
            } };
        },
        .c_name => .{ .c_name = .{
            .id = try reader.readU32(),
            .name = try reader.readStringU16(),
        } },
        .leave => .{ .leave = try reader.readU32() },
        .p_msg => .{ .p_msg = try readChat(&reader) },
        .g_msg => .{ .g_msg = try readChat(&reader) },
        _ => .{ .unknown = raw_command },
    };
}

/// Decodes a `GETINFO` reply, which is the one server message that is not a
/// bare `reply`: on success it carries a list of `(id, name)` rows.
/// `storage` must be large enough for the advertised count.
pub fn decodeGetInfoReply(payload: []const u8, storage: []ClientInfo) !GetInfoReply {
    var reader = bytes.Reader.init(payload, .big);
    const raw_command = try reader.readU8();
    if (Command.fromByte(raw_command) != .get_info) return error.NotGetInfo;

    const raw_result = try reader.readU8();
    const result = Result.fromByte(raw_result) orelse .fail;
    if (reader.remaining() == 0) return .{ .result = result, .clients = storage[0..0] };

    const count = try reader.readU16();
    if (count > storage.len) return error.BufferTooSmall;
    for (storage[0..count]) |*client| {
        client.* = .{
            .id = try reader.readU32(),
            .name = try reader.readStringU16(),
        };
    }
    return .{ .result = result, .clients = storage[0..count] };
}

fn readHostText(reader: *bytes.Reader) ![]const u8 {
    const length = try reader.readU32With(host_endian);
    return reader.readSlice(length);
}

fn readChat(reader: *bytes.Reader) !Chat {
    return .{
        .from_id = try reader.readU32(),
        .text = try readHostText(reader),
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "command byte mapping" {
    try std.testing.expectEqual(Command.heartbeat, Command.fromByte(0).?);
    try std.testing.expectEqual(Command.broadcast, Command.fromByte(4).?);
    try std.testing.expectEqual(Command.c_name, Command.fromByte(101).?);
    try std.testing.expectEqual(Command.g_msg, Command.fromByte(104).?);
    try std.testing.expectEqual(@as(?Command, null), Command.fromByte(5));
    try std.testing.expectEqual(@as(?Command, null), Command.fromByte(100));
}

test "frame prefix is big-endian and excludes itself" {
    const gpa = std.testing.allocator;
    const encoded = try frame(gpa, &.{ 0x01, 0x02, 0x03 });
    defer gpa.free(encoded);

    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x03, 0x01, 0x02, 0x03 }, encoded);
}

test "readFrame accepts a complete payload" {
    var reader = bytes.Reader.init(&.{ 0x00, 0x00, 0x00, 0x03, 0x01, 0x02, 0x03 }, .big);
    const payload = try readFrame(&reader);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x02, 0x03 }, payload);
    try std.testing.expect(reader.atEnd());
}

test "readFrame rejects oversized and truncated frames" {
    var oversized = bytes.Reader.init(&.{ 0x00, 0x01, 0x00, 0x01 }, .big);
    try std.testing.expectError(error.FrameTooLarge, readFrame(&oversized));

    var truncated = bytes.Reader.init(&.{ 0x00, 0x00, 0x00, 0x04, 0x01 }, .big);
    try std.testing.expectError(error.Truncated, readFrame(&truncated));
}

test "peekCommand validates the first byte" {
    try std.testing.expectEqual(Command.heartbeat, try peekCommand(&.{0}));
    try std.testing.expectError(error.EmptyPayload, peekCommand(&.{}));
    try std.testing.expectError(error.UnknownCommand, peekCommand(&.{99}));
}

test "SETNAME payload layout" {
    const gpa = std.testing.allocator;
    const payload = try encodeSetName(gpa, "alice");
    defer gpa.free(payload);

    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 5, 'a', 'l', 'i', 'c', 'e' }, payload);
    const decoded = try decodeClient(payload);
    try std.testing.expectEqualStrings("alice", decoded.set_name);
}

test "SENDTEXT uses big-endian id and host-order text length" {
    const gpa = std.testing.allocator;
    const payload = try encodeSendText(gpa, 7, "hi");
    defer gpa.free(payload);

    var expected_writer = bytes.Writer.init(gpa, .big);
    defer expected_writer.deinit();
    try expected_writer.writeU8(@backingInt(Command.send_text));
    try expected_writer.writeU32(7);
    try expected_writer.writeU32With(2, host_endian);
    try expected_writer.writeBytes("hi");
    const expected = try expected_writer.finish();
    defer gpa.free(expected);
    try std.testing.expectEqualSlices(u8, expected, payload);

    const decoded = try decodeClient(payload);
    try std.testing.expectEqual(@as(u32, 7), decoded.send_text.to_id);
    try std.testing.expectEqualStrings("hi", decoded.send_text.text);
}

test "BROADCAST payload layout" {
    const gpa = std.testing.allocator;
    const payload = try encodeBroadcast(gpa, "all");
    defer gpa.free(payload);

    var reader = bytes.Reader.init(payload, .big);
    try std.testing.expectEqual(@as(u8, 4), try reader.readU8());
    try std.testing.expectEqual(@as(u32, 3), try reader.readU32With(host_endian));
    try std.testing.expectEqualStrings("all", try reader.readSlice(3));

    const decoded = try decodeClient(payload);
    try std.testing.expectEqualStrings("all", decoded.broadcast);
}

test "GETINFO response layout" {
    const gpa = std.testing.allocator;
    const clients = [_]ClientInfo{
        .{ .id = 1, .name = "alice" },
        .{ .id = 2, .name = "bob" },
    };
    const payload = try encodeGetInfoResponse(gpa, &clients);
    defer gpa.free(payload);

    try std.testing.expectEqual(@as(usize, 24), payload.len);
    var reader = bytes.Reader.init(payload, .big);
    try std.testing.expectEqual(@as(u8, 2), try reader.readU8());
    try std.testing.expectEqual(@as(u8, 0), try reader.readU8());
    try std.testing.expectEqual(@as(u16, 2), try reader.readU16());
    try std.testing.expectEqual(@as(u32, 1), try reader.readU32());
    try std.testing.expectEqual(@as(u16, 5), try reader.readU16());
    try std.testing.expectEqualStrings("alice", try reader.readSlice(5));
}

test "server push payload layouts" {
    const gpa = std.testing.allocator;

    const cname = try encodeCName(gpa, 9, "neo");
    defer gpa.free(cname);
    try std.testing.expectEqualSlices(u8, &.{ 101, 0, 0, 0, 9, 0, 3, 'n', 'e', 'o' }, cname);

    const leave = try encodeLeave(gpa, 9);
    defer gpa.free(leave);
    try std.testing.expectEqualSlices(u8, &.{ 102, 0, 0, 0, 9 }, leave);

    const pmsg = try encodePmsg(gpa, 9, "yo");
    defer gpa.free(pmsg);
    var reader = bytes.Reader.init(pmsg, .big);
    try std.testing.expectEqual(@as(u8, 103), try reader.readU8());
    try std.testing.expectEqual(@as(u32, 9), try reader.readU32());
    try std.testing.expectEqual(@as(u32, 2), try reader.readU32With(host_endian));
    try std.testing.expectEqualStrings("yo", try reader.readSlice(2));
}

test "decode server replies and pushes" {
    const gpa = std.testing.allocator;

    const reply = try encodeReply(gpa, .set_name, .success);
    defer gpa.free(reply);
    const decoded_reply = try decodeServer(reply);
    try std.testing.expectEqual(Command.set_name, decoded_reply.reply.command);
    try std.testing.expectEqual(Result.success, decoded_reply.reply.result);

    const cname = try encodeCName(gpa, 5, "bob");
    defer gpa.free(cname);
    const decoded_cname = try decodeServer(cname);
    try std.testing.expectEqual(@as(u32, 5), decoded_cname.c_name.id);
    try std.testing.expectEqualStrings("bob", decoded_cname.c_name.name);

    const gmsg = try encodeGmsg(gpa, 5, "hello");
    defer gpa.free(gmsg);
    const decoded_gmsg = try decodeServer(gmsg);
    try std.testing.expectEqual(@as(u32, 5), decoded_gmsg.g_msg.from_id);
    try std.testing.expectEqualStrings("hello", decoded_gmsg.g_msg.text);
}

test "unknown and truncated payloads are reported" {
    const unknown = try decodeClient(&.{99});
    try std.testing.expectEqual(@as(u8, 99), unknown.unknown);

    try std.testing.expectError(error.Truncated, decodeClient(&.{1}));
    try std.testing.expectError(error.Truncated, decodeClient(&.{ 3, 0, 0, 0, 7 }));
    try std.testing.expectError(error.Truncated, decodeServer(&.{ 103, 0, 0 }));
}

/// Golden bytes produced by the upstream C++ implementation.
///
/// Generated by `tools/interop/hello_codec.cpp`, which builds and parses these
/// messages with the original `DGrowBuffer` / `DReadBuffer`. The fixture is what
/// makes the "host byte order for text lengths" claim testable rather than
/// assumed. Regenerate with the command in `doc/rtcbook/hello-protocol.md`.
/// It lives under `src/` because `@embedFile` cannot leave the module root.
const interop_vectors = @embedFile("hello_vectors.txt");

test "encoding matches the upstream C++ implementation byte for byte" {
    const gpa = std.testing.allocator;

    var lines = std.mem.splitScalar(u8, interop_vectors, '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        const separator = std.mem.indexOfScalar(u8, trimmed, '=') orelse return error.TestUnexpectedResult;
        const name = trimmed[0..separator];
        const upstream_hex = trimmed[separator + 1 ..];

        const payload = try encodeVector(gpa, name);
        defer gpa.free(payload);

        // The `encode*` helpers return payloads; `frame` adds the length prefix,
        // which is what the upstream `Send*` helpers put on the wire.
        const encoded = try frame(gpa, payload);
        defer gpa.free(encoded);

        const zig_hex = try hex.encodeAlloc(gpa, encoded, .upper);
        defer gpa.free(zig_hex);

        if (!std.mem.eql(u8, upstream_hex, zig_hex)) {
            std.debug.print(
                "interop vector '{s}' differs\n  upstream: {s}\n  zig     : {s}\n",
                .{ name, upstream_hex, zig_hex },
            );
            return error.TestUnexpectedResult;
        }
        checked += 1;
    }

    try std.testing.expectEqual(@as(usize, 14), checked);
}

/// Each upstream vector must also decode back to the fields it was built from.
/// This catches encoder/decoder pairs that agree with each other but not with
/// the original bytes.
fn encodeVector(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, name, "cs_heartbeat")) return encodeHeartbeat(gpa);
    if (std.mem.eql(u8, name, "cs_getinfo")) return encodeGetInfo(gpa);
    if (std.mem.eql(u8, name, "cs_setname")) return encodeSetName(gpa, "alice");
    if (std.mem.eql(u8, name, "cs_setname_utf8")) return encodeSetName(gpa, "\xe4\xbd\xa0");
    if (std.mem.eql(u8, name, "cs_sendtext")) return encodeSendText(gpa, 0x01020304, "hi");
    if (std.mem.eql(u8, name, "cs_broadcast")) return encodeBroadcast(gpa, "hello");
    if (std.mem.eql(u8, name, "cs_broadcast_empty")) return encodeBroadcast(gpa, "");
    if (std.mem.eql(u8, name, "sc_reply_setname_ok")) return encodeReply(gpa, .set_name, .success);
    if (std.mem.eql(u8, name, "sc_reply_sendtext_fail")) return encodeReply(gpa, .send_text, .fail);
    if (std.mem.eql(u8, name, "sc_cname")) return encodeCName(gpa, 0x01020304, "bob");
    if (std.mem.eql(u8, name, "sc_leave")) return encodeLeave(gpa, 0x01020304);
    if (std.mem.eql(u8, name, "sc_pmsg")) return encodePmsg(gpa, 0x01020304, "hi");
    if (std.mem.eql(u8, name, "sc_gmsg")) return encodeGmsg(gpa, 0x01020304, "hello");
    if (std.mem.eql(u8, name, "sc_getinfo_reply")) {
        const clients = [_]ClientInfo{
            .{ .id = 1, .name = "alice" },
            .{ .id = 0x01020304, .name = "bob" },
        };
        return encodeGetInfoResponse(gpa, &clients);
    }
    std.debug.print("unknown interop vector: {s}\n", .{name});
    return error.TestUnexpectedResult;
}

test "upstream vectors decode to the expected fields" {
    var lines = std.mem.splitScalar(u8, interop_vectors, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        const separator = std.mem.indexOfScalar(u8, trimmed, '=') orelse return error.TestUnexpectedResult;
        const name = trimmed[0..separator];

        const encoded = try hex.decodeAlloc(std.testing.allocator, trimmed[separator + 1 ..]);
        defer std.testing.allocator.free(encoded);

        var reader = bytes.Reader.init(encoded, .big);
        const payload = try readFrame(&reader);
        try std.testing.expectEqual(@as(usize, 0), reader.remaining());

        if (std.mem.startsWith(u8, name, "cs_")) {
            const message = try decodeClient(payload);
            try expectClientVector(name, message);
        } else {
            const message = try decodeServer(payload);
            try expectServerVector(name, message, payload);
        }
    }
}

fn expectClientVector(name: []const u8, message: ClientMessage) !void {
    if (std.mem.eql(u8, name, "cs_heartbeat")) return std.testing.expect(message == .heartbeat);
    if (std.mem.eql(u8, name, "cs_getinfo")) return std.testing.expect(message == .get_info);
    if (std.mem.eql(u8, name, "cs_setname")) {
        try std.testing.expectEqualStrings("alice", message.set_name);
        return;
    }
    if (std.mem.eql(u8, name, "cs_setname_utf8")) {
        try std.testing.expectEqualStrings("\xe4\xbd\xa0", message.set_name);
        return;
    }
    if (std.mem.eql(u8, name, "cs_sendtext")) {
        try std.testing.expectEqual(@as(u32, 0x01020304), message.send_text.to_id);
        try std.testing.expectEqualStrings("hi", message.send_text.text);
        return;
    }
    if (std.mem.eql(u8, name, "cs_broadcast")) {
        try std.testing.expectEqualStrings("hello", message.broadcast);
        return;
    }
    if (std.mem.eql(u8, name, "cs_broadcast_empty")) {
        try std.testing.expectEqualStrings("", message.broadcast);
        return;
    }
    std.debug.print("unexpected client vector: {s}\n", .{name});
    return error.TestUnexpectedResult;
}

fn expectServerVector(name: []const u8, message: ServerMessage, payload: []const u8) !void {
    if (std.mem.eql(u8, name, "sc_reply_setname_ok")) {
        try std.testing.expectEqual(Command.set_name, message.reply.command);
        try std.testing.expectEqual(Result.success, message.reply.result);
        return;
    }
    if (std.mem.eql(u8, name, "sc_reply_sendtext_fail")) {
        try std.testing.expectEqual(Command.send_text, message.reply.command);
        try std.testing.expectEqual(Result.fail, message.reply.result);
        return;
    }
    if (std.mem.eql(u8, name, "sc_cname")) {
        try std.testing.expectEqual(@as(u32, 0x01020304), message.c_name.id);
        try std.testing.expectEqualStrings("bob", message.c_name.name);
        return;
    }
    if (std.mem.eql(u8, name, "sc_leave")) {
        try std.testing.expectEqual(@as(u32, 0x01020304), message.leave);
        return;
    }
    if (std.mem.eql(u8, name, "sc_pmsg")) {
        try std.testing.expectEqual(@as(u32, 0x01020304), message.p_msg.from_id);
        try std.testing.expectEqualStrings("hi", message.p_msg.text);
        return;
    }
    if (std.mem.eql(u8, name, "sc_gmsg")) {
        try std.testing.expectEqual(@as(u32, 0x01020304), message.g_msg.from_id);
        try std.testing.expectEqualStrings("hello", message.g_msg.text);
        return;
    }
    if (std.mem.eql(u8, name, "sc_getinfo_reply")) {
        var storage: [4]ClientInfo = undefined;
        const reply = try decodeGetInfoReply(payload, &storage);
        try std.testing.expectEqual(Result.success, reply.result);
        try std.testing.expectEqual(@as(usize, 2), reply.clients.len);
        try std.testing.expectEqual(@as(u32, 1), reply.clients[0].id);
        try std.testing.expectEqualStrings("alice", reply.clients[0].name);
        try std.testing.expectEqual(@as(u32, 0x01020304), reply.clients[1].id);
        try std.testing.expectEqualStrings("bob", reply.clients[1].name);
        return;
    }
    std.debug.print("unexpected server vector: {s}\n", .{name});
    return error.TestUnexpectedResult;
}
