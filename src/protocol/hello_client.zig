//! HelloRTC client.
//!
//! A small blocking client: sends length-prefixed payloads and reads replies.
//! The lesson is deliberately synchronous; see `doc/zig/0.17-notes.md` for the
//! Windows limitation that prevents safely unblocking a read from another
//! thread in Zig 0.17.0.

const std = @import("std");
const net = @import("../common/net.zig");
const hello = @import("hello.zig");

pub const Client = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    stream: net.Stream,
    connected: bool = true,

    pub fn connect(
        io: std.Io,
        gpa: std.mem.Allocator,
        host: []const u8,
        port: u16,
        timeout_ms: u64,
    ) !Client {
        return .{
            .io = io,
            .gpa = gpa,
            .stream = try net.connect(io, host, port, timeout_ms),
        };
    }

    /// Closes the connection. Do not call this while another thread is blocked
    /// in `recv`: the 0.17.0 Windows backend aborts in that case.
    pub fn close(self: *Client) void {
        if (!self.connected) return;
        self.connected = false;
        self.stream.shutdown(self.io, .both) catch {};
        self.stream.close(self.io);
    }

    pub fn send(self: *Client, payload: []const u8) !void {
        if (!self.connected) return error.ClientClosed;
        try net.writeFrame(self.io, self.stream, payload);
    }

    /// Returns null on a clean shutdown. Caller owns the returned payload.
    pub fn recv(self: *Client, max_bytes: usize) !?[]u8 {
        return net.readFrameAlloc(self.io, &self.stream, self.gpa, max_bytes) catch |err| switch (err) {
            error.EndOfStream => null,
            else => return err,
        };
    }
};

/// Prints one decoded server message in a stable, human-readable form.
pub fn printMessage(writer: *std.Io.Writer, message: hello.ServerMessage) !void {
    switch (message) {
        .reply => |reply| try writer.print(
            "[reply] {s} -> {s}\n",
            .{ reply.command.name(), @tagName(reply.result) },
        ),
        .c_name => |info| try writer.print(
            "[cname] id={d} name={s}\n",
            .{ info.id, info.name },
        ),
        .leave => |id| try writer.print("[leave] id={d}\n", .{id}),
        .p_msg => |chat| try writer.print(
            "[pm] id={d}: {s}\n",
            .{ chat.from_id, chat.text },
        ),
        .g_msg => |chat| try writer.print(
            "[group] id={d}: {s}\n",
            .{ chat.from_id, chat.text },
        ),
        .unknown => |command| try writer.print(
            "[unknown] command={d}\n",
            .{command},
        ),
    }
}

/// Reads, decodes and prints one server message. Returns false on clean EOF.
pub fn printNext(client: *Client, writer: *std.Io.Writer) !bool {
    const payload = try client.recv(hello.max_frame_bytes) orelse return false;
    defer client.gpa.free(payload);
    try printPayload(writer, payload);
    return true;
}

/// Decodes and prints one payload.
///
/// A successful GETINFO reply carries the roster, which `decodeServer`
/// deliberately does not parse because the slice must borrow caller storage.
/// This is the place that owns that storage.
pub fn printPayload(writer: *std.Io.Writer, payload: []const u8) !void {
    const message = hello.decodeServer(payload) catch |err| {
        try writer.print("[decode] {s}\n", .{@errorName(err)});
        return;
    };

    if (message == .reply and message.reply.command == .get_info and payload.len > 2) {
        var storage: [64]hello.ClientInfo = undefined;
        const reply = hello.decodeGetInfoReply(payload, &storage) catch |err| {
            try writer.print("[decode] {s}\n", .{@errorName(err)});
            return;
        };
        try writer.print("[info] {d} client(s)\n", .{reply.clients.len});
        for (reply.clients) |info| {
            try writer.print("  id={d} name={s}\n", .{ info.id, info.name });
        }
        return;
    }

    try printMessage(writer, message);
}
