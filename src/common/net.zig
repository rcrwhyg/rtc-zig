//! Thin TCP and UDP helpers over `std.Io.net`.
//!
//! The goal is not to hide Zig's I/O model, but to give the lessons one place
//! for the patterns that repeat: parse an address, connect with a timeout, read
//! an exact number of bytes, write a whole payload, and send or receive one
//! datagram.

const std = @import("std");

pub const IpAddress = std.Io.net.IpAddress;
pub const Stream = std.Io.net.Stream;
pub const Server = std.Io.net.Server;
pub const Socket = std.Io.net.Socket;
pub const IncomingMessage = std.Io.net.IncomingMessage;
pub const ListenOptions = IpAddress.ListenOptions;
pub const ConnectOptions = IpAddress.ConnectOptions;

/// Parses an IPv4 or IPv6 literal. `text` must not include a port.
pub fn parseAddress(text: []const u8, port: u16) !IpAddress {
    return IpAddress.parse(text, port);
}

/// Connects to the IP literal `host` on `port`.
///
/// A zero timeout waits using the supplied `io`. Zig 0.17.1's built-in
/// backends panic when given a non-zero connect timeout, so this wrapper
/// rejects one with `error.TimeoutUnsupported` until the standard library
/// implements it.
pub fn connect(io: std.Io, host: []const u8, port: u16, timeout_ms: u64) !Stream {
    if (timeout_ms != 0) return error.TimeoutUnsupported;
    const address = try parseAddress(host, port);
    return address.connect(io, .{ .mode = .stream });
}

/// Reads exactly `buffer.len` bytes or returns `error.EndOfStream`.
///
/// TCP is a byte stream: a single read may return fewer bytes, so callers that
/// expect a fixed-size header must loop. That loop lives here.
pub fn readExact(io: std.Io, stream: *const Stream, buffer: []u8) !void {
    var position: usize = 0;
    while (position < buffer.len) {
        var iovec = [_][]u8{buffer[position..]};
        var control: [0]u8 = .{};
        const result = try stream.readWithControl(io, &iovec, &control);
        const count = result.data_len;
        if (count == 0) return error.EndOfStream;
        position += count;
    }
}

/// Performs one read. Returns 0 on a clean shutdown.
pub fn readSome(io: std.Io, stream: *const Stream, buffer: []u8) !usize {
    var iovec = [_][]u8{buffer};
    var control: [0]u8 = .{};
    const result = try stream.readWithControl(io, &iovec, &control);
    return result.data_len;
}

/// Writes all bytes and flushes the underlying buffered socket writer.
pub fn writeAll(io: std.Io, stream: Stream, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

/// Reads one big-endian length-prefixed payload. Caller owns the result.
pub fn readFrameAlloc(
    io: std.Io,
    stream: *const Stream,
    gpa: std.mem.Allocator,
    max_bytes: usize,
) ![]u8 {
    var header: [4]u8 = undefined;
    try readExact(io, stream, &header);
    const length: usize = std.mem.readInt(u32, &header, .big);
    if (length > max_bytes) return error.FrameTooLarge;
    const payload = try gpa.alloc(u8, length);
    errdefer gpa.free(payload);
    try readExact(io, stream, payload);
    return payload;
}

/// Writes one big-endian length-prefixed payload in a single buffered pass.
pub fn writeFrame(io: std.Io, stream: Stream, payload: []const u8) !void {
    if (payload.len > std.math.maxInt(u32)) return error.FrameTooLarge;
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeInt(u32, @intCast(payload.len), .big);
    try writer.interface.writeAll(payload);
    try writer.interface.flush();
}

/// RFC 4571 framing: a 16-bit big-endian length precedes every frame. ICE-TCP
/// uses this shim for STUN messages and for the media that follows them.
pub fn writeRfc4571Frame(io: std.Io, stream: Stream, payload: []const u8) !void {
    if (payload.len > std.math.maxInt(u16)) return error.FrameTooLarge;
    var header: [2]u8 = undefined;
    std.mem.writeInt(u16, &header, @intCast(payload.len), .big);

    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(&header);
    try writer.interface.writeAll(payload);
    try writer.interface.flush();
}

/// Reads one RFC 4571 frame into `buffer`. The returned slice borrows from it.
pub fn readRfc4571Frame(io: std.Io, stream: *const Stream, buffer: []u8) ![]u8 {
    var header: [2]u8 = undefined;
    try readExact(io, stream, &header);
    const length: usize = std.mem.readInt(u16, &header, .big);
    if (length > buffer.len) return error.FrameTooLarge;
    try readExact(io, stream, buffer[0..length]);
    return buffer[0..length];
}

/// STUN over TCP frames itself with the 20-byte header's length field
/// (RFC 5389 section 7.2.2); there is no extra prefix.
pub fn writeStunFrame(io: std.Io, stream: Stream, message: []const u8) !void {
    try writeAll(io, stream, message);
}

/// Reads one STUN message from a stream. The returned slice borrows `buffer`.
pub fn readStunFrame(io: std.Io, stream: *const Stream, buffer: []u8) ![]u8 {
    if (buffer.len < 20) return error.FrameTooLarge;
    try readExact(io, stream, buffer[0..20]);
    const body_length: usize = std.mem.readInt(u16, buffer[2..4], .big);
    if (body_length % 4 != 0) return error.InvalidFrame;
    const total = 20 + body_length;
    if (total > buffer.len) return error.FrameTooLarge;
    try readExact(io, stream, buffer[20..total]);
    return buffer[0..total];
}

/// Binds a UDP socket. Port 0 asks the system for an ephemeral port; read it
/// back from `socket.address.getPort()`.
pub fn bindUdp(io: std.Io, host: []const u8, port: u16) !Socket {
    const address = try parseAddress(host, port);
    return address.bind(io, .{ .mode = .dgram });
}

/// Sends one datagram to `host:port`.
pub fn sendDatagram(
    io: std.Io,
    socket: *const Socket,
    host: []const u8,
    port: u16,
    payload: []const u8,
) !void {
    var destination = try parseAddress(host, port);
    try socket.send(io, &destination, payload);
}

/// Sends one datagram to an address returned by `receiveDatagram`. This is how
/// STUN and RTCP replies are routed back to the source of a request.
pub fn sendDatagramTo(
    io: std.Io,
    socket: *const Socket,
    destination: *const IpAddress,
    payload: []const u8,
) !void {
    try socket.send(io, destination, payload);
}

/// Receives one datagram.
///
/// Waits using `io`. Zig 0.17.1's `Threaded` backend reports
/// `error.ConcurrencyUnavailable` for `Socket.receiveTimeout` on Windows, so a
/// timed receive is not portable across the built-in backends; callers that
/// need a deadline must arrange cancellation separately.
pub fn receiveDatagram(io: std.Io, socket: *const Socket, buffer: []u8) !IncomingMessage {
    return socket.receive(io, buffer);
}

test "address parsing and port access" {
    const address = try parseAddress("127.0.0.1", 9000);
    try std.testing.expectEqual(@as(u16, 9000), address.getPort());

    const v6 = try parseAddress("::1", 1234);
    try std.testing.expectEqual(@as(u16, 1234), v6.getPort());
    try std.testing.expectError(error.ParseFailed, parseAddress("not-an-ip", 1));
}

test "loopback echo with exact reads and writes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    try std.testing.expectError(error.TimeoutUnsupported, connect(io, "127.0.0.1", 1, 1));

    var bind_address = try parseAddress("127.0.0.1", 0);
    var server = try bind_address.listen(io, .{});
    defer server.deinit(io);

    const port = server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, echoOnce, .{ io, &server });
    defer thread.join();

    var stream = try connect(io, "127.0.0.1", port, 0);
    defer stream.close(io);

    try writeAll(io, stream, "ping");
    var response: [4]u8 = undefined;
    try readExact(io, &stream, &response);
    try std.testing.expectEqualStrings("ping", &response);
}

fn echoOnce(io: std.Io, server: *Server) void {
    const stream = server.accept(io) catch return;
    defer stream.close(io);

    var request: [4]u8 = undefined;
    var received: usize = 0;
    while (received < request.len) {
        const count = readSome(io, &stream, request[received..]) catch return;
        if (count == 0) return;
        received += count;
    }
    writeAll(io, stream, &request) catch return;
}

test "RFC 4571 frames keep their 16-bit length prefix" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var bind_address = try parseAddress("127.0.0.1", 0);
    var server = try bind_address.listen(io, .{});
    defer server.deinit(io);

    const port = server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, rfc4571EchoOnce, .{ io, &server });
    defer thread.join();

    var stream = try connect(io, "127.0.0.1", port, 0);
    defer stream.close(io);

    try writeRfc4571Frame(io, stream, "hello");
    var response: [64]u8 = undefined;
    const frame = try readRfc4571Frame(io, &stream, &response);
    try std.testing.expectEqualStrings("hello", frame);
}

fn rfc4571EchoOnce(io: std.Io, server: *Server) void {
    const stream = server.accept(io) catch return;
    defer stream.close(io);

    var buffer: [64]u8 = undefined;
    const frame = readRfc4571Frame(io, &stream, &buffer) catch return;
    writeRfc4571Frame(io, stream, frame) catch return;
}

test "STUN over TCP is framed by its own length field" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var bind_address = try parseAddress("127.0.0.1", 0);
    var server = try bind_address.listen(io, .{});
    defer server.deinit(io);

    const port = server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, stunFrameEchoOnce, .{ io, &server });
    defer thread.join();

    var stream = try connect(io, "127.0.0.1", port, 0);
    defer stream.close(io);

    // A minimal STUN-shaped message: type, length (4), cookie, transaction id.
    var message: [24]u8 = undefined;
    message[0] = 0x00;
    message[1] = 0x01;
    message[2] = 0x00;
    message[3] = 0x04;
    message[4] = 0x21;
    message[5] = 0x12;
    message[6] = 0xa4;
    message[7] = 0x42;
    @memset(message[8..], 0x11);
    try writeStunFrame(io, stream, &message);
    var response: [64]u8 = undefined;
    const frame = try readStunFrame(io, &stream, &response);
    try std.testing.expectEqualSlices(u8, &message, frame);
}

fn stunFrameEchoOnce(io: std.Io, server: *Server) void {
    const stream = server.accept(io) catch return;
    defer stream.close(io);

    var buffer: [64]u8 = undefined;
    const frame = readStunFrame(io, &stream, &buffer) catch return;
    writeStunFrame(io, stream, frame) catch return;
}

test "udp datagram loopback keeps message boundaries" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var server = try bindUdp(io, "127.0.0.1", 0);
    defer server.close(io);
    var client = try bindUdp(io, "127.0.0.1", 0);
    defer client.close(io);

    const client_port = client.address.getPort();
    try sendDatagram(io, &client, "127.0.0.1", server.address.getPort(), "ping");

    var buffer: [64]u8 = undefined;
    const request = try receiveDatagram(io, &server, &buffer);
    try std.testing.expectEqualStrings("ping", request.data);
    try std.testing.expectEqual(client_port, request.from.getPort());

    // Replying to `from` is how a STUN server addresses its response.
    try sendDatagramTo(io, &server, &request.from, "pong");
    const reply = try receiveDatagram(io, &client, &buffer);
    try std.testing.expectEqualStrings("pong", reply.data);
}
