//! HelloRTC server.
//!
//! Thread model: one accept thread, one reader thread per client, and one
//! shared sender thread. Encoded frames are posted to a bounded FIFO that the
//! sender thread drains, mirroring the upstream `ServerSend` `DMsgQueue`
//! (`DTCPServer.cpp:58-60,344-346`): capacity 500 and the newest frame is
//! dropped when the queue is full, because `AsyncSend` ignores the failure of
//! `PostQueueMsg`. See `doc/rtcbook/hello-protocol.md` for the wire format and
//! `doc/rtcbook/reference-defects.md` for `U-SERVER-SEND-QUEUE`. The upstream
//! `m_gCounter` is uninitialized (`U-NET-COUNTER`); this server starts at 1.

const std = @import("std");
const net = @import("../common/net.zig");
const hello = @import("hello.zig");

pub const Config = struct {
    host: []const u8 = "0.0.0.0",
    port: u16 = 9000,
    backlog: u31 = 128,
};

/// Capacity of the outbound queue, the `DMsgQueue` default `maxSize`.
const send_queue_capacity = 500;

const Outgoing = struct {
    client: *Client,
    payload: []u8,
};

/// Bounded FIFO of encoded frames waiting for a socket write.
///
/// `post` refuses a message once the queue is full and counts the drop. That
/// matches upstream: `PostQueueMsg` returns 2 and `AsyncSend` ignores the
/// result, so the newest frame is lost rather than the oldest.
const SendQueue = struct {
    items: std.ArrayList(Outgoing) = .empty,
    dropped: u64 = 0,

    fn post(self: *SendQueue, gpa: std.mem.Allocator, client: *Client, payload: []const u8) !bool {
        if (self.items.items.len >= send_queue_capacity) {
            self.dropped += 1;
            return false;
        }
        const copy = try gpa.dupe(u8, payload);
        errdefer gpa.free(copy);
        try self.items.append(gpa, .{ .client = client, .payload = copy });
        return true;
    }

    fn pop(self: *SendQueue) ?Outgoing {
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0);
    }

    fn clear(self: *SendQueue, gpa: std.mem.Allocator) void {
        for (self.items.items) |item| gpa.free(item.payload);
        self.items.deinit(gpa);
        self.items = .empty;
    }
};

pub const Server = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    listener: net.Server,
    clients: std.ArrayList(*Client) = .empty,
    mutex: std.Io.Mutex = .init,
    next_id: u32 = 1,
    running: std.atomic.Value(bool) = .init(true),
    accept_thread: ?std.Thread = null,
    send_thread: ?std.Thread = null,
    send_mutex: std.Io.Mutex = .init,
    send_cond: std.Io.Condition = .init,
    send_queue: SendQueue = .{},
    send_running: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(usize) = .init(0),
    started: bool = false,
    resources_freed: bool = false,

    /// Binds and listens. Call `start` to begin accepting connections.
    pub fn init(io: std.Io, gpa: std.mem.Allocator, config: Config) !Server {
        var address = try net.parseAddress(config.host, config.port);
        const listener = try address.listen(io, .{
            .kernel_backlog = config.backlog,
            .reuse_address = true,
        });
        return .{ .io = io, .gpa = gpa, .listener = listener };
    }

    /// The actual bound port (useful when `config.port` is 0).
    pub fn port(self: *const Server) u16 {
        return self.listener.socket.address.getPort();
    }

    pub fn activeCount(self: *const Server) usize {
        return self.active.load(.acquire);
    }

    /// Frames dropped because the send queue was full.
    pub fn droppedSends(self: *Server) u64 {
        self.send_mutex.lock(self.io) catch return self.send_queue.dropped;
        defer self.send_mutex.unlock(self.io);
        return self.send_queue.dropped;
    }

    pub fn start(self: *Server) !void {
        if (self.started) return error.AlreadyStarted;
        self.started = true;
        errdefer self.started = false;

        self.send_running.store(true, .release);
        self.send_thread = try std.Thread.spawn(.{}, sendLoop, .{self});
        errdefer self.stopSendThread();

        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    /// Stops accepting and joins all threads.
    ///
    /// Connected clients are not forcibly interrupted (the 0.17.0 Windows
    /// backend aborts a blocked read when another thread calls `shutdown`), so
    /// `stop` waits for them to disconnect.
    pub fn stop(self: *Server) void {
        if (!self.started) return;
        if (!self.running.swap(false, .acq_rel)) return;

        // Unblock `accept` with a throwaway loopback connection. If that is not
        // possible (bind address is not reachable via loopback), close the
        // listener instead.
        const woke = self.wakeAccept();
        if (!woke) self.listener.deinit(self.io);
        if (self.accept_thread) |thread| {
            thread.join();
            self.accept_thread = null;
        }
        if (woke) self.listener.deinit(self.io);

        // Do not call `shutdown` on a client socket from this thread: the
        // 0.17.0 Windows backend turns the resulting CANCELLED status into
        // `unreachable`. Instead, wait for peers to disconnect so each client
        // reader observes EOF on its own thread.
        while (self.active.load(.acquire) != 0) {
            self.io.sleep(.fromMilliseconds(5), .awake) catch break;
        }

        self.mutex.lock(self.io) catch return;
        for (self.clients.items) |client| {
            if (client.thread) |thread| thread.join();
        }
        // Stop the sender before freeing any client: queued frames refer to
        // clients, and the sender reads those pointers even when it skips a
        // dead one.
        self.stopSendThread();
        for (self.clients.items) |client| {
            if (client.name) |name| self.gpa.free(name);
            client.closeStream();
            self.gpa.destroy(client);
        }
        self.clients.deinit(self.gpa);
        self.clients = .empty;
        self.mutex.unlock(self.io);
        self.started = false;
        self.resources_freed = true;
    }

    pub fn deinit(self: *Server) void {
        if (self.started) self.stop();
        if (!self.resources_freed) {
            self.listener.deinit(self.io);
            self.clients.deinit(self.gpa);
            self.clients = .empty;
            self.resources_freed = true;
        }
    }

    fn sendLoop(self: *Server) void {
        while (true) {
            self.send_mutex.lock(self.io) catch return;
            while (self.send_queue.items.items.len == 0 and self.send_running.load(.acquire)) {
                self.send_cond.wait(self.io, &self.send_mutex) catch {
                    self.send_mutex.unlock(self.io);
                    return;
                };
            }
            if (self.send_queue.items.items.len == 0) {
                self.send_mutex.unlock(self.io);
                return;
            }
            const item = self.send_queue.pop() orelse {
                self.send_mutex.unlock(self.io);
                return;
            };
            self.send_mutex.unlock(self.io);

            if (item.client.alive.load(.acquire)) {
                net.writeFrame(self.io, item.client.stream, item.payload) catch |err| {
                    // As in the mutex version: a peer may close between the
                    // snapshot and this write, and 0.17 Windows reports that as
                    // `error.Unexpected`. Mark it dead; the reader thread still
                    // owns the actual close.
                    std.log.debug("HelloRTC send to {d}: {s}", .{ item.client.id, @errorName(err) });
                    item.client.alive.store(false, .release);
                };
            }
            self.gpa.free(item.payload);
        }
    }

    fn stopSendThread(self: *Server) void {
        const thread = self.send_thread orelse return;
        self.send_thread = null;

        self.send_mutex.lock(self.io) catch {
            thread.join();
            return;
        };
        self.send_running.store(false, .release);
        self.send_cond.signal(self.io);
        self.send_mutex.unlock(self.io);
        thread.join();

        self.send_mutex.lock(self.io) catch return;
        defer self.send_mutex.unlock(self.io);
        self.send_queue.clear(self.gpa);
    }

    /// Copies `payload` into the send queue. Frames for dead clients and frames
    /// posted after shutdown are ignored.
    fn queueSend(self: *Server, client: *Client, payload: []const u8) void {
        if (!client.alive.load(.acquire)) return;

        self.send_mutex.lock(self.io) catch return;
        defer self.send_mutex.unlock(self.io);
        if (!self.send_running.load(.acquire)) return;

        const queued = self.send_queue.post(self.gpa, client, payload) catch return;
        if (!queued) {
            std.log.warn("HelloRTC send queue full, dropping frame for {d}", .{client.id});
            return;
        }
        self.send_cond.signal(self.io);
    }

    fn acceptLoop(self: *Server) void {
        while (self.running.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch |err| {
                if (!self.running.load(.acquire)) break;
                std.log.warn("HelloRTC accept failed: {s}", .{@errorName(err)});
                self.io.sleep(.fromMilliseconds(10), .awake) catch break;
                continue;
            };
            if (!self.running.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            self.spawnClient(stream) catch |err| {
                std.log.warn("HelloRTC client rejected: {s}", .{@errorName(err)});
                stream.close(self.io);
            };
        }
    }

    fn spawnClient(self: *Server, stream: net.Stream) !void {
        const client = try self.gpa.create(Client);
        errdefer self.gpa.destroy(client);
        client.* = .{ .server = self, .stream = stream, .id = 0 };

        try self.mutex.lock(self.io);
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        client.id = id;
        self.clients.append(self.gpa, client) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        self.mutex.unlock(self.io);

        _ = self.active.fetchAdd(1, .acq_rel);
        client.thread = std.Thread.spawn(.{}, clientLoop, .{client}) catch |err| {
            _ = self.active.fetchSub(1, .acq_rel);
            client.alive.store(false, .release);
            self.removeClient(client);
            return err;
        };
    }

    /// Only used when a thread could not be spawned. Normal disconnects stay in
    /// the list (marked dead) so `stop` can join and free them.
    fn removeClient(self: *Server, client: *Client) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        for (self.clients.items, 0..) |item, index| {
            if (item == client) {
                _ = self.clients.swapRemove(index);
                return;
            }
        }
    }

    fn clientLoop(client: *Client) void {
        const server = client.server;
        defer {
            client.alive.store(false, .release);
            client.closeStream();
            server.broadcastLeave(client.id);
            _ = server.active.fetchSub(1, .acq_rel);
        }

        std.log.info("HelloRTC client {d} connected", .{client.id});
        while (server.running.load(.acquire) and client.alive.load(.acquire)) {
            const payload = net.readFrameAlloc(
                server.io,
                &client.stream,
                server.gpa,
                hello.max_frame_bytes,
            ) catch |err| {
                if (err != error.EndOfStream and server.running.load(.acquire)) {
                    std.log.info("HelloRTC client {d} read: {s}", .{ client.id, @errorName(err) });
                }
                break;
            };
            defer server.gpa.free(payload);
            server.handle(client, payload) catch |err| {
                std.log.warn("HelloRTC client {d} handler: {s}", .{ client.id, @errorName(err) });
            };
        }
        std.log.info("HelloRTC client {d} disconnected", .{client.id});
    }

    fn handle(self: *Server, client: *Client, payload: []const u8) !void {
        switch (try hello.decodeClient(payload)) {
            .heartbeat => self.reply(client, .heartbeat, .success),
            .set_name => |name| self.setName(client, name),
            .get_info => try self.sendInfo(client),
            .send_text => |request| self.sendText(client, request),
            .broadcast => |text| {
                const message = try hello.encodeGmsg(self.gpa, client.id, text);
                defer self.gpa.free(message);
                self.sendToAll(message, null);
                self.reply(client, .broadcast, .success);
            },
            .unknown => |command| {
                std.log.info("HelloRTC client {d} sent unknown command {d}", .{ client.id, command });
            },
        }
    }

    fn setName(self: *Server, client: *Client, name: []const u8) void {
        if (name.len > std.math.maxInt(u16)) {
            self.reply(client, .set_name, .fail);
            return;
        }

        const copy = self.gpa.dupe(u8, name) catch {
            self.reply(client, .set_name, .fail);
            return;
        };

        self.mutex.lock(self.io) catch {
            self.gpa.free(copy);
            return;
        };
        const old = client.name;
        client.name = copy;
        self.mutex.unlock(self.io);
        if (old) |value| self.gpa.free(value);

        self.reply(client, .set_name, .success);
        self.broadcastCName(client.id, copy);
    }

    fn sendInfo(self: *Server, client: *Client) !void {
        const payload = blk: {
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);

            var infos = try self.gpa.alloc(hello.ClientInfo, self.clients.items.len);
            defer self.gpa.free(infos);

            var count: usize = 0;
            for (self.clients.items) |item| {
                if (!item.alive.load(.acquire)) continue;
                infos[count] = .{ .id = item.id, .name = item.name orelse "" };
                count += 1;
            }
            break :blk try hello.encodeGetInfoResponse(self.gpa, infos[0..count]);
        };
        defer self.gpa.free(payload);
        self.queueSend(client, payload);
    }

    fn sendText(self: *Server, from: *Client, request: hello.SendText) void {
        const target = self.findClient(request.to_id) orelse {
            self.reply(from, .send_text, .fail);
            return;
        };

        const payload = hello.encodePmsg(self.gpa, from.id, request.text) catch {
            self.reply(from, .send_text, .fail);
            return;
        };
        defer self.gpa.free(payload);

        self.queueSend(target, payload);
        self.reply(from, .send_text, .success);
    }

    fn findClient(self: *Server, id: u32) ?*Client {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        for (self.clients.items) |client| {
            if (client.id == id and client.alive.load(.acquire)) return client;
        }
        return null;
    }

    fn reply(self: *Server, client: *Client, command: hello.Command, result: hello.Result) void {
        const payload = hello.encodeReply(self.gpa, command, result) catch return;
        defer self.gpa.free(payload);
        self.queueSend(client, payload);
    }

    fn broadcastCName(self: *Server, id: u32, name: []const u8) void {
        const payload = hello.encodeCName(self.gpa, id, name) catch return;
        defer self.gpa.free(payload);
        self.sendToAll(payload, null);
    }

    fn broadcastLeave(self: *Server, id: u32) void {
        const payload = hello.encodeLeave(self.gpa, id) catch return;
        defer self.gpa.free(payload);
        self.sendToAll(payload, id);
    }

    fn sendToAll(self: *Server, payload: []const u8, except_id: ?u32) void {
        const clients = self.snapshotClients() catch return;
        defer self.gpa.free(clients);
        for (clients) |client| {
            if (except_id) |id| {
                if (client.id == id) continue;
            }
            self.queueSend(client, payload);
        }
    }

    fn snapshotClients(self: *Server) ![]*Client {
        self.mutex.lock(self.io) catch return error.Canceled;
        defer self.mutex.unlock(self.io);
        var list: std.ArrayList(*Client) = .empty;
        errdefer list.deinit(self.gpa);
        for (self.clients.items) |client| {
            if (client.alive.load(.acquire)) try list.append(self.gpa, client);
        }
        return list.toOwnedSlice(self.gpa);
    }

    fn wakeAccept(self: *Server) bool {
        const bound_port = self.listener.socket.address.getPort();
        for ([_][]const u8{ "127.0.0.1", "::1" }) |host| {
            var address = net.parseAddress(host, bound_port) catch continue;
            const stream = address.connect(self.io, .{ .mode = .stream }) catch continue;
            stream.close(self.io);
            return true;
        }
        return false;
    }
};

const Client = struct {
    server: *Server,
    stream: net.Stream,
    id: u32,
    name: ?[]u8 = null,
    alive: std.atomic.Value(bool) = .init(true),
    closed: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn closeStream(self: *Client) void {
        if (!self.closed.swap(true, .acq_rel)) {
            self.stream.close(self.server.io);
        }
    }
};

test "send queue is bounded and keeps FIFO order" {
    const gpa = std.testing.allocator;
    var client: Client = undefined;

    var queue: SendQueue = .{};
    defer queue.clear(gpa);

    var index: usize = 0;
    while (index < send_queue_capacity) : (index += 1) {
        try std.testing.expect(try queue.post(gpa, &client, "frame"));
    }
    try std.testing.expectEqual(send_queue_capacity, queue.items.items.len);

    // The 501st frame is refused, matching `PostQueueMsg` returning 2.
    try std.testing.expect(!try queue.post(gpa, &client, "frame"));
    try std.testing.expectEqual(@as(u64, 1), queue.dropped);

    const first = queue.pop().?;
    defer gpa.free(first.payload);
    try std.testing.expectEqual(&client, first.client);
    try std.testing.expectEqualStrings("frame", first.payload);
}

test "server handles setname, getinfo and broadcast" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var server = try Server.init(io, gpa, .{ .host = "127.0.0.1", .port = 0 });
    defer server.deinit();
    try server.start();

    var stream = try net.connect(io, "127.0.0.1", server.port(), 0);
    defer stream.close(io);

    const setname = try hello.encodeSetName(gpa, "alice");
    defer gpa.free(setname);
    try net.writeFrame(io, stream, setname);

    const reply_payload = try net.readFrameAlloc(io, &stream, gpa, hello.max_frame_bytes);
    defer gpa.free(reply_payload);
    const reply = try hello.decodeServer(reply_payload);
    try std.testing.expectEqual(hello.Command.set_name, reply.reply.command);
    try std.testing.expectEqual(hello.Result.success, reply.reply.result);

    const cname_payload = try net.readFrameAlloc(io, &stream, gpa, hello.max_frame_bytes);
    defer gpa.free(cname_payload);
    const cname = try hello.decodeServer(cname_payload);
    try std.testing.expectEqualStrings("alice", cname.c_name.name);

    const getinfo = try hello.encodeGetInfo(gpa);
    defer gpa.free(getinfo);
    try net.writeFrame(io, stream, getinfo);

    const info_payload = try net.readFrameAlloc(io, &stream, gpa, hello.max_frame_bytes);
    defer gpa.free(info_payload);
    const info_reply = try hello.decodeServer(info_payload);
    try std.testing.expectEqual(hello.Command.get_info, info_reply.reply.command);

    const broadcast = try hello.encodeBroadcast(gpa, "hello all");
    defer gpa.free(broadcast);
    try net.writeFrame(io, stream, broadcast);

    const gmsg_payload = try net.readFrameAlloc(io, &stream, gpa, hello.max_frame_bytes);
    defer gpa.free(gmsg_payload);
    const gmsg = try hello.decodeServer(gmsg_payload);
    try std.testing.expectEqualStrings("hello all", gmsg.g_msg.text);

    const broadcast_reply_payload = try net.readFrameAlloc(io, &stream, gpa, hello.max_frame_bytes);
    defer gpa.free(broadcast_reply_payload);
    const broadcast_reply = try hello.decodeServer(broadcast_reply_payload);
    try std.testing.expectEqual(hello.Command.broadcast, broadcast_reply.reply.command);
}
