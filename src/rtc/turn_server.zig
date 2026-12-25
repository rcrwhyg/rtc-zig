//! TURN server state machine (RFC 5766, plus RFC 6062 TCP allocations).
//!
//! The server never touches sockets: `handle` consumes one client message and
//! returns a `Reply` describing what the caller must do (write a response,
//! send a datagram from the relay socket, open a TCP connection, or start
//! relaying bytes). That keeps the protocol logic testable and lets the same
//! state machine drive UDP and TCP transports.
//!
//! Implemented:
//!   - long-term credentials with a per-user key, 401/438/441 and per-username
//!     allocation quotas (RFC 5766 sections 4 and 6.2);
//!   - stateless nonces with a configurable lifetime;
//!   - EVEN-PORT and RESERVATION-TOKEN (RFC 5766 section 14.6/14.9);
//!   - allocation, permission and channel lifetimes;
//!   - TCP allocations: Connect, ConnectionBind, CONNECTION-ID, ConnectionAttempt
//!     indications, duplicate detection (446) and connect failure (447).
//!
//! All authenticated request transactions are cached for 40 seconds (bounded
//! to `max_transactions`) by 5-tuple, transaction ID, method and request hash.
//! This covers Refresh, permissions, ChannelBind, Connect (including pending
//! and completed async responses) and ConnectionBind; retransmissions replay
//! the original bytes without repeating side effects. Successful Allocate
//! responses remain available for the allocation lifetime. Not implemented:
//! TLS on the control connection and incoming peer connections in the lesson
//! runtime (the state machine exposes `incomingPeer`).

const std = @import("std");
const stun = @import("stun.zig");
const turn = @import("turn.zig");

pub const Error = turn.Error || error{ NoAllocation, UnknownUser };

pub const permission_lifetime_ns: i64 = 300 * std.time.ns_per_s;
pub const channel_lifetime_ns: i64 = 600 * std.time.ns_per_s;
pub const connection_timeout_ns: i64 = 30 * std.time.ns_per_s;
/// RFC 5766 requires at least 30 s; holding longer keeps a companion port
/// usable while the first allocation is being set up.
pub const reservation_lifetime_ns: i64 = 300 * std.time.ns_per_s;
/// RFC 8489 section 6.3.1 / RFC 8656 section 4 retransmission cache window.
pub const transaction_lifetime_ns: i64 = 40 * std.time.ns_per_s;
pub const max_transactions: usize = 1024;
pub const max_lifetime_s: u32 = 3600;

pub const Transport = enum {
    udp,
    tcp,

    pub fn text(self: Transport) []const u8 {
        return switch (self) {
            .udp => "udp",
            .tcp => "tcp",
        };
    }
};

pub const Permission = struct {
    family: stun.Family,
    address: [16]u8,
    expires_ns: i64,
};

pub const ChannelBinding = struct {
    number: u16,
    peer: stun.SocketAddress,
    expires_ns: i64,
};

pub const Reservation = struct {
    token: [8]u8,
    address: stun.SocketAddress,
    expires_ns: i64,
};

pub const Allocation = struct {
    client: stun.SocketAddress,
    relay: stun.SocketAddress,
    expires_ns: i64,
    lifetime_s: u32,
    creation_transaction_id: [12]u8,
    creation_response: ?[]u8 = null,
    /// Borrowed from `Options.users`: the same username must own every
    /// non-Allocate request on this 5-tuple (RFC 5766 section 4, 441).
    username: []const u8,
    key: [16]u8,
    transport: Transport = .udp,
    permissions: std.ArrayList(Permission),
    channels: std.ArrayList(ChannelBinding),

    fn deinit(self: *Allocation, gpa: std.mem.Allocator) void {
        if (self.creation_response) |response| gpa.free(response);
        self.permissions.deinit(gpa);
        self.channels.deinit(gpa);
    }

    fn permissionFor(self: *Allocation, peer: stun.SocketAddress, now_ns: i64) ?*Permission {
        for (self.permissions.items) |*permission| {
            if (permission.expires_ns < now_ns) continue;
            if (permission.family != peer.family) continue;
            if (!std.mem.eql(u8, &permission.address, &peer.address)) continue;
            return permission;
        }
        return null;
    }

    fn channelForNumber(self: *Allocation, number: u16, now_ns: i64) ?*ChannelBinding {
        for (self.channels.items) |*binding| {
            if (binding.number == number and binding.expires_ns >= now_ns) return binding;
        }
        return null;
    }

    fn channelForPeer(self: *Allocation, peer: stun.SocketAddress, now_ns: i64) ?*ChannelBinding {
        for (self.channels.items) |*binding| {
            if (binding.expires_ns < now_ns) continue;
            if (!std.mem.eql(u8, &binding.peer.address, &peer.address)) continue;
            if (binding.peer.port != peer.port) continue;
            if (binding.peer.family != peer.family) continue;
            return binding;
        }
        return null;
    }

    /// RFC 5766 section 9: a channel number and a peer address each map to at
    /// most one binding, so adding one removes conflicting entries.
    fn bind(self: *Allocation, gpa: std.mem.Allocator, number: u16, peer: stun.SocketAddress, now_ns: i64) !void {
        var index: usize = 0;
        while (index < self.channels.items.len) {
            const current = self.channels.items[index];
            if (current.number == number or sameAddress(current.peer, peer)) {
                _ = self.channels.swapRemove(index);
                continue;
            }
            index += 1;
        }
        try self.channels.append(gpa, .{
            .number = number,
            .peer = peer,
            .expires_ns = now_ns + channel_lifetime_ns,
        });
    }
};

pub const ConnectionState = enum { pending, bound };

/// One TCP peer data connection (RFC 6062).
pub const PeerConnection = struct {
    id: u32,
    /// The control connection's 5-tuple, which identifies the allocation.
    client: stun.SocketAddress,
    peer: stun.SocketAddress,
    state: ConnectionState = .pending,
    expires_ns: i64,
    transaction_id: [12]u8,
    request_hash: u64 = 0,
};

pub const BindAction = struct {
    connection_id: u32,
    peer: stun.SocketAddress,
};

pub const Reply = struct {
    /// Response for the client, owned by the caller.
    response: ?[]u8 = null,
    /// Datagram for `relay_peer`, sent from the allocation's relay socket.
    relay_index: ?usize = null,
    relay_peer: stun.SocketAddress = undefined,
    relay_payload: []const u8 = &.{},
    /// Datagram for the allocation's client, already wrapped.
    client_index: ?usize = null,
    client_payload: ?[]u8 = null,
    /// The caller must open a TCP connection to this peer, then call
    /// `connectResult` with `connection_id`.
    connect_peer: ?stun.SocketAddress = null,
    connection_id: ?u32 = null,
    /// The caller should now relay bytes between the client data connection
    /// and the peer data connection.
    bound_connection: ?BindAction = null,

    pub fn deinit(self: *Reply, gpa: std.mem.Allocator) void {
        if (self.response) |bytes| gpa.free(bytes);
        if (self.client_payload) |bytes| gpa.free(bytes);
        self.* = .{};
    }
};

pub const Options = struct {
    realm: []const u8,
    /// Must outlive the server; allocation usernames point into this slice.
    users: []const turn.User,
    nonce_lifetime_ns: i64 = 10 * std.time.ns_per_min,
};

/// One issued nonce, kept alive by the caller so `Auth` slices stay valid.
pub const Nonce = struct {
    text: [turn.NonceIssuer.text_length]u8,

    pub fn slice(self: *const Nonce) []const u8 {
        return self.text[0..];
    }
};

/// The relay addresses offered by the runtime for the next Allocate.
pub const RelayOffer = struct {
    /// Port used by the current allocation. For EVEN-PORT it must be even.
    primary: stun.SocketAddress,
    /// Port primary+1, already bound by the caller, for EVEN-PORT with R=1.
    reserved: ?stun.SocketAddress = null,
};

const Authenticated = struct {
    user_index: usize,
    auth: turn.Auth,
};

const AuthResult = union(enum) {
    ok: Authenticated,
    unauthorized,
    stale_nonce: struct { username: []const u8, key: [16]u8 },
    wrong_credentials: struct { username: []const u8, key: [16]u8, nonce: []const u8 },
};

const TransportRequest = union(enum) {
    ok: Transport,
    bad_request,
    unsupported,
};

const Transaction = struct {
    client: stun.SocketAddress,
    transaction_id: [12]u8,
    method: u16,
    request_hash: u64,
    expires_ns: i64,
    /// Null while an asynchronous Connect is still pending.
    response: ?[]u8 = null,

    fn deinit(self: *Transaction, gpa: std.mem.Allocator) void {
        if (self.response) |bytes| gpa.free(bytes);
        self.* = undefined;
    }
};

const TransactionLookup = union(enum) {
    miss,
    pending,
    conflict,
    hit: []const u8,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    options: Options,
    nonces: turn.NonceIssuer,
    secret: [32]u8,
    token_counter: u32 = 0,
    allocations: std.ArrayList(Allocation),
    reservations: std.ArrayList(Reservation),
    connections: std.ArrayList(PeerConnection),
    transactions: std.ArrayList(Transaction),
    next_connection_id: u32 = 1,
    relay_requests: usize = 0,
    permissions_added: usize = 0,
    channels_bound: usize = 0,
    dropped: usize = 0,
    expired: usize = 0,
    unauthorized_requests: usize = 0,
    stale_nonces: usize = 0,
    wrong_credentials_requests: usize = 0,
    quota_rejections: usize = 0,
    connection_requests: usize = 0,
    connections_bound: usize = 0,
    connection_failures: usize = 0,
    connection_timeouts: usize = 0,
    transaction_replays: usize = 0,
    transaction_evictions: usize = 0,
    indication_counter: u64 = 1,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) std.Io.RandomSecureError!Server {
        var secret: [32]u8 = undefined;
        try io.randomSecure(secret[0..]);
        return initWithSecret(gpa, options, secret);
    }

    /// Deterministic constructor for tests and lessons.
    pub fn initWithSecret(gpa: std.mem.Allocator, options: Options, secret: [32]u8) Server {
        return .{
            .gpa = gpa,
            .options = options,
            .nonces = .{ .secret = secret, .lifetime_ns = options.nonce_lifetime_ns },
            .secret = secret,
            .allocations = .empty,
            .reservations = .empty,
            .connections = .empty,
            .transactions = .empty,
        };
    }

    pub fn deinit(self: *Server) void {
        for (self.allocations.items) |*allocation| allocation.deinit(self.gpa);
        self.allocations.deinit(self.gpa);
        self.reservations.deinit(self.gpa);
        self.connections.deinit(self.gpa);
        for (self.transactions.items) |*transaction| transaction.deinit(self.gpa);
        self.transactions.deinit(self.gpa);
    }

    /// Issues the nonce the server would currently accept. Clients use this in
    /// place of an SDP/out-of-band exchange.
    pub fn currentNonce(self: *const Server, now_ns: i64) Nonce {
        var nonce: Nonce = undefined;
        _ = self.nonces.issue(now_ns, &nonce.text);
        return nonce;
    }

    pub fn allocationIndex(self: *const Server, client: stun.SocketAddress) ?usize {
        for (self.allocations.items, 0..) |allocation, index| {
            if (sameAddress(allocation.client, client)) return index;
        }
        return null;
    }

    pub fn connectionIndex(self: *const Server, id: u32) ?usize {
        for (self.connections.items, 0..) |connection, index| {
            if (connection.id == id) return index;
        }
        return null;
    }

    /// Handles one client message. `offer` is only used by Allocate; the
    /// runtime owns the sockets and decides which ports it can provide.
    pub fn handle(
        self: *Server,
        raw: []const u8,
        from: stun.SocketAddress,
        now_ns: i64,
        offer: RelayOffer,
    ) Error!Reply {
        self.expire(now_ns);

        if (turn.parseChannelData(raw)) |channel_data| {
            return self.handleChannelData(channel_data, from, now_ns);
        }

        var message = try stun.parse(self.gpa, raw);
        defer message.deinit(self.gpa);

        const result = self.authenticate(raw, &message, from, now_ns);
        switch (result) {
            .unauthorized => {
                self.unauthorized_requests += 1;
                return .{ .response = try self.unauthorizedResponse(&message, now_ns) };
            },
            .stale_nonce => |stale| {
                self.stale_nonces += 1;
                var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
                const nonce = self.nonces.issue(now_ns, &nonce_buffer);
                return .{ .response = try self.errorResponseWith(&message, 438, "Stale Nonce", .{
                    .username = stale.username,
                    .realm = self.options.realm,
                    .nonce = nonce,
                    .key = stale.key,
                }) };
            },
            .wrong_credentials => |wrong| {
                self.wrong_credentials_requests += 1;
                return .{ .response = try self.errorResponseWith(&message, 441, "Wrong Credentials", .{
                    .username = wrong.username,
                    .realm = self.options.realm,
                    .nonce = wrong.nonce,
                    .key = wrong.key,
                }) };
            },
            .ok => |authenticated| {
                if (message.class == .indication) {
                    if (message.method == stun.method.send) return self.handleSend(&message, from, now_ns);
                    return .{};
                }
                if (message.class != .request) return .{};

                const request_hash = transactionHash(raw);
                switch (self.lookupTransaction(from, &message, request_hash)) {
                    .hit => |response| {
                        self.transaction_replays += 1;
                        return .{ .response = try self.gpa.dupe(u8, response) };
                    },
                    .pending => {
                        self.transaction_replays += 1;
                        return .{};
                    },
                    .conflict => return self.errorReply(&message, 400, "Bad Request", authenticated.auth),
                    .miss => {},
                }

                var reply = switch (message.method) {
                    stun.method.allocate => try self.handleAllocate(&message, from, now_ns, offer, authenticated),
                    stun.method.refresh => try self.handleRefresh(&message, from, now_ns, authenticated),
                    stun.method.create_permission => try self.handleCreatePermission(&message, from, now_ns, authenticated),
                    stun.method.channel_bind => try self.handleChannelBind(&message, from, now_ns, authenticated),
                    stun.method.connect => try self.handleConnect(&message, from, now_ns, authenticated, request_hash),
                    stun.method.connection_bind => try self.handleConnectionBind(&message, from, now_ns, authenticated),
                    else => Reply{},
                };
                try self.rememberTransaction(from, &message, request_hash, now_ns, &reply);
                return reply;
            },
        }
    }

    /// Handles a datagram that arrived on an allocation's relay socket.
    pub fn peerData(
        self: *Server,
        allocation_index: usize,
        peer: stun.SocketAddress,
        payload: []const u8,
        now_ns: i64,
    ) Error!?Reply {
        self.expire(now_ns);
        if (allocation_index >= self.allocations.items.len) return null;
        const allocation = &self.allocations.items[allocation_index];
        if (allocation.transport != .udp) return null;
        if (allocation.permissionFor(peer, now_ns) == null) {
            self.dropped += 1;
            return null;
        }

        if (allocation.channelForPeer(peer, now_ns)) |binding| {
            const wrapped = try turn.buildChannelData(self.gpa, binding.number, payload);
            return .{ .client_index = allocation_index, .client_payload = wrapped };
        }

        var transaction: [12]u8 = @splat(0);
        std.mem.writeInt(u64, transaction[4..12], self.indication_counter, .big);
        self.indication_counter += 1;

        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        const auth = self.allocationAuth(allocation, &nonce_buffer, now_ns);
        const wrapped = try turn.buildDataIndication(self.gpa, transaction, peer, payload, auth);
        return .{ .client_index = allocation_index, .client_payload = wrapped };
    }

    /// RFC 6062 section 5.3: a peer connected to the TCP relay address. Returns
    /// the ConnectionAttempt indication to send over the control connection, or
    /// null when the allocation or permission does not allow it.
    pub fn incomingPeer(
        self: *Server,
        client: stun.SocketAddress,
        peer: stun.SocketAddress,
        now_ns: i64,
    ) Error!?[]u8 {
        self.expire(now_ns);
        const index = self.allocationIndex(client) orelse return null;
        const allocation = &self.allocations.items[index];
        if (allocation.transport != .tcp) return null;
        if (allocation.permissionFor(peer, now_ns) == null) return null;

        const id = self.newConnectionId();
        try self.connections.append(self.gpa, .{
            .id = id,
            .client = client,
            .peer = peer,
            .expires_ns = now_ns + connection_timeout_ns,
            .transaction_id = @splat(0),
        });

        var transaction: [12]u8 = @splat(0);
        std.mem.writeInt(u64, transaction[4..12], self.indication_counter, .big);
        self.indication_counter += 1;

        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        const auth = self.allocationAuth(allocation, &nonce_buffer, now_ns);
        return try turn.buildConnectionAttempt(self.gpa, transaction, peer, id, auth);
    }

    /// Second phase of Connect: the runtime reports whether the outgoing TCP
    /// connection succeeded. Returns the response to send on the control
    /// connection.
    pub fn connectResult(self: *Server, id: u32, now_ns: i64, succeeded: bool) Error![]u8 {
        self.expire(now_ns);
        const index = self.connectionIndex(id) orelse return error.NoAllocation;
        const connection = self.connections.items[index];
        const allocation_index = self.allocationIndex(connection.client) orelse {
            _ = self.connections.swapRemove(index);
            return error.NoAllocation;
        };

        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        const allocation = &self.allocations.items[allocation_index];
        const auth = self.allocationAuth(allocation, &nonce_buffer, now_ns);

        if (!succeeded) {
            _ = self.connections.swapRemove(index);
            self.connection_failures += 1;
            const response = try self.buildError(
                stun.method.connect,
                connection.transaction_id,
                447,
                "Connection Timeout or Failure",
                auth,
            );
            try self.completeTransaction(
                connection.client,
                connection.transaction_id,
                connection.request_hash,
                now_ns,
                response,
            );
            return response;
        }

        var address_value: [20]u8 = undefined;
        const address = stun.writeAddressValue(connection.peer, connection.transaction_id, true, &address_value);
        var id_value: [4]u8 = undefined;
        std.mem.writeInt(u32, &id_value, id, .big);
        const attributes = [_]stun.AttributeInput{
            .{ .kind = turn.attribute_kind.xor_peer_address, .value = address },
            .{ .kind = turn.attribute_kind.connection_id, .value = &id_value },
        };
        const response = try turn.buildSuccessResponse(
            self.gpa,
            stun.method.connect,
            connection.transaction_id,
            &attributes,
            auth,
        );
        try self.completeTransaction(
            connection.client,
            connection.transaction_id,
            connection.request_hash,
            now_ns,
            response,
        );
        return response;
    }

    /// Drops expired allocations, permissions, channel bindings, reservations
    /// and pending TCP connections. Called at the start of every handler, and
    /// safe to call from a timer.
    pub fn expire(self: *Server, now_ns: i64) void {
        var index: usize = 0;
        while (index < self.allocations.items.len) {
            const allocation = &self.allocations.items[index];
            if (allocation.expires_ns <= now_ns) {
                allocation.deinit(self.gpa);
                _ = self.allocations.swapRemove(index);
                self.expired += 1;
                continue;
            }

            var permission_index: usize = 0;
            while (permission_index < allocation.permissions.items.len) {
                if (allocation.permissions.items[permission_index].expires_ns <= now_ns) {
                    _ = allocation.permissions.swapRemove(permission_index);
                    continue;
                }
                permission_index += 1;
            }

            var channel_index: usize = 0;
            while (channel_index < allocation.channels.items.len) {
                if (allocation.channels.items[channel_index].expires_ns <= now_ns) {
                    _ = allocation.channels.swapRemove(channel_index);
                    continue;
                }
                channel_index += 1;
            }
            index += 1;
        }

        var reservation_index: usize = 0;
        while (reservation_index < self.reservations.items.len) {
            if (self.reservations.items[reservation_index].expires_ns <= now_ns) {
                _ = self.reservations.swapRemove(reservation_index);
                continue;
            }
            reservation_index += 1;
        }

        var connection_index: usize = 0;
        while (connection_index < self.connections.items.len) {
            const connection = self.connections.items[connection_index];
            const allocation_alive = self.allocationIndex(connection.client) != null;
            const bind_expired = connection.state == .pending and connection.expires_ns <= now_ns;
            if (!allocation_alive or bind_expired) {
                if (bind_expired) self.connection_timeouts += 1;
                _ = self.connections.swapRemove(connection_index);
                continue;
            }
            connection_index += 1;
        }

        var transaction_index: usize = 0;
        while (transaction_index < self.transactions.items.len) {
            if (self.transactions.items[transaction_index].expires_ns <= now_ns) {
                self.transactions.items[transaction_index].deinit(self.gpa);
                _ = self.transactions.swapRemove(transaction_index);
                continue;
            }
            transaction_index += 1;
        }
    }

    // -----------------------------------------------------------------------
    // Authentication
    // -----------------------------------------------------------------------

    fn authenticate(
        self: *Server,
        raw: []const u8,
        message: *const stun.Message,
        from: stun.SocketAddress,
        now_ns: i64,
    ) AuthResult {
        const username = message.attribute(stun.attribute_kind.username) orelse return .unauthorized;
        const user_index = self.findUser(username) orelse return .unauthorized;
        const user = &self.options.users[user_index];

        const realm = message.attribute(stun.attribute_kind.realm) orelse return .unauthorized;
        if (!std.mem.eql(u8, realm, self.options.realm)) return .unauthorized;

        const nonce = message.attribute(stun.attribute_kind.nonce) orelse return .unauthorized;
        switch (self.nonces.status(nonce, now_ns)) {
            .valid => {},
            .stale => return .{ .stale_nonce = .{ .username = user.username, .key = user.key(self.options.realm) } },
            .malformed => return .unauthorized,
        }

        const key = user.key(self.options.realm);
        if (!stun.verifyIntegrity(raw, key[0..])) return .unauthorized;

        if (message.method != stun.method.allocate) {
            if (self.allocationIndex(from)) |index| {
                if (!std.mem.eql(u8, self.allocations.items[index].username, user.username)) {
                    return .{ .wrong_credentials = .{
                        .username = user.username,
                        .key = key,
                        .nonce = nonce,
                    } };
                }
            }
        }

        return .{ .ok = .{
            .user_index = user_index,
            .auth = .{
                .username = user.username,
                .realm = self.options.realm,
                .nonce = nonce,
                .key = key,
            },
        } };
    }

    fn findUser(self: *const Server, username: []const u8) ?usize {
        for (self.options.users, 0..) |user, index| {
            if (std.mem.eql(u8, user.username, username)) return index;
        }
        return null;
    }

    // -----------------------------------------------------------------------
    // Request handlers
    // -----------------------------------------------------------------------

    fn handleAllocate(
        self: *Server,
        message: *const stun.Message,
        from: stun.SocketAddress,
        now_ns: i64,
        offer: RelayOffer,
        authenticated: Authenticated,
    ) Error!Reply {
        const auth = authenticated.auth;

        if (self.allocationIndex(from)) |index| {
            const allocation = &self.allocations.items[index];
            if (!std.mem.eql(u8, allocation.username, auth.username)) {
                return self.errorReply(message, 441, "Wrong Credentials", auth);
            }
            if (std.mem.eql(u8, &allocation.creation_transaction_id, &message.transaction_id)) {
                const original = allocation.creation_response orelse
                    return self.errorReply(message, 437, "Allocation Mismatch", auth);
                return .{ .response = try self.gpa.dupe(u8, original) };
            }
            return self.errorReply(message, 437, "Allocation Mismatch", auth);
        }

        const lifetime = self.requestedLifetime(message);

        const transport = switch (self.requestedTransport(message)) {
            .ok => |value| value,
            .bad_request => return self.errorReply(message, 400, "Bad Request", auth),
            .unsupported => return self.errorReply(message, 442, "Unsupported Transport Protocol", auth),
        };

        var even_port: ?bool = null;
        if (message.attribute(turn.attribute_kind.even_port)) |value| {
            if (value.len != 1) return self.errorReply(message, 400, "Bad Request", auth);
            even_port = (value[0] & turn.even_port_reserve_flag) != 0;
        }

        var reservation_token: ?[8]u8 = null;
        if (message.attribute(turn.attribute_kind.reservation_token)) |value| {
            if (value.len != 8) return self.errorReply(message, 400, "Bad Request", auth);
            reservation_token = value[0..8].*;
        }

        if (reservation_token != null and even_port != null) {
            return self.errorReply(message, 400, "Bad Request", auth);
        }
        // RFC 6062 section 4.1: TCP allocations do not use the UDP-only
        // port-selection attributes.
        if (transport == .tcp and (reservation_token != null or even_port != null)) {
            return self.errorReply(message, 400, "Bad Request", auth);
        }

        if (!self.withinQuota(auth.username)) {
            self.quota_rejections += 1;
            return self.errorReply(message, 486, "Allocation Quota Reached", auth);
        }

        var relay = offer.primary;
        var granted_token: ?[8]u8 = null;
        var appended_reservation = false;
        errdefer {
            if (appended_reservation) _ = self.reservations.pop();
        }
        if (reservation_token) |wanted| {
            const reserved = self.takeReservation(wanted, now_ns) orelse {
                return self.errorReply(message, 508, "Insufficient Capacity", auth);
            };
            relay = reserved;
        } else if (even_port) |reserve_next| {
            if (relay.port % 2 != 0) {
                return self.errorReply(message, 508, "Insufficient Capacity", auth);
            }
            if (reserve_next) {
                const reserved = offer.reserved orelse {
                    return self.errorReply(message, 508, "Insufficient Capacity", auth);
                };
                if (@as(u32, reserved.port) != @as(u32, relay.port) + 1) {
                    return self.errorReply(message, 508, "Insufficient Capacity", auth);
                }
                granted_token = self.makeToken(relay);
                try self.reservations.append(self.gpa, .{
                    .token = granted_token.?,
                    .address = reserved,
                    .expires_ns = now_ns + reservation_lifetime_ns,
                });
                appended_reservation = true;
            }
        }

        var allocation = Allocation{
            .client = from,
            .relay = relay,
            .expires_ns = now_ns + @as(i64, lifetime) * std.time.ns_per_s,
            .lifetime_s = lifetime,
            .creation_transaction_id = message.transaction_id,
            .username = auth.username,
            .key = auth.key,
            .transport = transport,
            .permissions = .empty,
            .channels = .empty,
        };
        const response = try self.allocateResponse(message, &allocation, now_ns, granted_token);
        errdefer self.gpa.free(response);
        const cached_response = try self.gpa.dupe(u8, response);
        allocation.creation_response = cached_response;

        try self.allocations.append(self.gpa, allocation);
        self.relay_requests += 1;
        return .{ .response = response };
    }

    fn allocateResponse(
        self: *Server,
        message: *const stun.Message,
        allocation: *const Allocation,
        now_ns: i64,
        granted_token: ?[8]u8,
    ) Error![]u8 {
        var relay_value: [20]u8 = undefined;
        const relay_attribute = stun.writeAddressValue(allocation.relay, message.transaction_id, true, &relay_value);
        var mapped_value: [20]u8 = undefined;
        const mapped_attribute = stun.writeAddressValue(allocation.client, message.transaction_id, true, &mapped_value);
        var lifetime_value: [4]u8 = undefined;
        std.mem.writeInt(u32, &lifetime_value, allocation.lifetime_s, .big);
        var token_value: [8]u8 = undefined;
        if (granted_token) |token| token_value = token;

        var attributes: std.ArrayList(stun.AttributeInput) = .empty;
        defer attributes.deinit(self.gpa);
        try attributes.append(self.gpa, .{ .kind = turn.attribute_kind.xor_relayed_address, .value = relay_attribute });
        try attributes.append(self.gpa, .{ .kind = stun.attribute_kind.xor_mapped_address, .value = mapped_attribute });
        try attributes.append(self.gpa, .{ .kind = turn.attribute_kind.lifetime, .value = &lifetime_value });
        if (granted_token != null) {
            try attributes.append(self.gpa, .{ .kind = turn.attribute_kind.reservation_token, .value = &token_value });
        }

        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        return turn.buildSuccessResponse(
            self.gpa,
            stun.method.allocate,
            message.transaction_id,
            attributes.items,
            self.allocationAuth(allocation, &nonce_buffer, now_ns),
        );
    }

    fn handleRefresh(
        self: *Server,
        message: *const stun.Message,
        from: stun.SocketAddress,
        now_ns: i64,
        authenticated: Authenticated,
    ) Error!Reply {
        const auth = authenticated.auth;
        const index = self.allocationIndex(from) orelse return self.allocationMismatch(message, auth);
        const lifetime = self.requestedLifetime(message);

        if (lifetime == 0) {
            // Snapshot what the response needs before removing the allocation.
            const username = self.allocations.items[index].username;
            const key = self.allocations.items[index].key;
            self.allocations.items[index].deinit(self.gpa);
            _ = self.allocations.swapRemove(index);
            self.removeConnectionsFor(from);

            var lifetime_value: [4]u8 = undefined;
            std.mem.writeInt(u32, &lifetime_value, 0, .big);
            const attributes = [_]stun.AttributeInput{
                .{ .kind = turn.attribute_kind.lifetime, .value = &lifetime_value },
            };
            var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
            const nonce = self.nonces.issue(now_ns, &nonce_buffer);
            return .{ .response = try turn.buildSuccessResponse(
                self.gpa,
                stun.method.refresh,
                message.transaction_id,
                &attributes,
                .{ .username = username, .realm = self.options.realm, .nonce = nonce, .key = key },
            ) };
        }

        const allocation = &self.allocations.items[index];
        allocation.lifetime_s = lifetime;
        allocation.expires_ns = now_ns + @as(i64, lifetime) * std.time.ns_per_s;

        var lifetime_value: [4]u8 = undefined;
        std.mem.writeInt(u32, &lifetime_value, lifetime, .big);
        const attributes = [_]stun.AttributeInput{
            .{ .kind = turn.attribute_kind.lifetime, .value = &lifetime_value },
        };
        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        return .{ .response = try turn.buildSuccessResponse(
            self.gpa,
            stun.method.refresh,
            message.transaction_id,
            &attributes,
            self.allocationAuth(allocation, &nonce_buffer, now_ns),
        ) };
    }

    fn handleCreatePermission(
        self: *Server,
        message: *const stun.Message,
        from: stun.SocketAddress,
        now_ns: i64,
        authenticated: Authenticated,
    ) Error!Reply {
        const auth = authenticated.auth;
        const index = self.allocationIndex(from) orelse return self.allocationMismatch(message, auth);
        const allocation = &self.allocations.items[index];

        var count: usize = 0;
        for (message.attributes) |attribute| {
            if (attribute.kind != turn.attribute_kind.xor_peer_address) continue;
            const peer = try stun.parseAddress(attribute.value, message.transaction_id, true);
            try self.addPermission(allocation, peer, now_ns);
            count += 1;
        }
        if (count == 0) return self.errorReply(message, 400, "Bad Request", auth);

        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        return .{ .response = try turn.buildSuccessResponse(
            self.gpa,
            stun.method.create_permission,
            message.transaction_id,
            &.{},
            self.allocationAuth(allocation, &nonce_buffer, now_ns),
        ) };
    }

    fn handleChannelBind(
        self: *Server,
        message: *const stun.Message,
        from: stun.SocketAddress,
        now_ns: i64,
        authenticated: Authenticated,
    ) Error!Reply {
        const auth = authenticated.auth;
        const index = self.allocationIndex(from) orelse return self.allocationMismatch(message, auth);
        const allocation = &self.allocations.items[index];
        // Channels are a UDP optimisation; TCP allocations use data
        // connections instead (RFC 6062 section 5.4).
        if (allocation.transport != .udp) return self.errorReply(message, 400, "Bad Request", auth);

        const number_value = message.attribute(turn.attribute_kind.channel_number) orelse
            return self.errorReply(message, 400, "Bad Request", auth);
        if (number_value.len < 2) return self.errorReply(message, 400, "Bad Request", auth);
        const number = std.mem.readInt(u16, number_value[0..2], .big);
        if (number < turn.channel_number.min or number > turn.channel_number.max) {
            return self.errorReply(message, 400, "Bad Request", auth);
        }

        const peer_value = message.attribute(turn.attribute_kind.xor_peer_address) orelse
            return self.errorReply(message, 400, "Bad Request", auth);
        const peer = try stun.parseAddress(peer_value, message.transaction_id, true);

        // RFC 5766 section 11.2: a channel needs an existing permission for
        // the peer address.
        if (allocation.permissionFor(peer, now_ns) == null) {
            return self.errorReply(message, 403, "Forbidden", auth);
        }

        try allocation.bind(self.gpa, number, peer, now_ns);
        self.channels_bound += 1;

        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        return .{ .response = try turn.buildSuccessResponse(
            self.gpa,
            stun.method.channel_bind,
            message.transaction_id,
            &.{},
            self.allocationAuth(allocation, &nonce_buffer, now_ns),
        ) };
    }

    fn handleConnect(
        self: *Server,
        message: *const stun.Message,
        from: stun.SocketAddress,
        now_ns: i64,
        authenticated: Authenticated,
        request_hash: u64,
    ) Error!Reply {
        const auth = authenticated.auth;
        const index = self.allocationIndex(from) orelse return self.allocationMismatch(message, auth);
        const allocation = &self.allocations.items[index];
        if (allocation.transport != .tcp) return self.errorReply(message, 437, "Allocation Mismatch", auth);

        const peer_value = message.attribute(turn.attribute_kind.xor_peer_address) orelse
            return self.errorReply(message, 400, "Bad Request", auth);
        const peer = try stun.parseAddress(peer_value, message.transaction_id, true);

        // RFC 6062 section 5.2: a second Connect for the same peer while the
        // first is pending or bound is a 446.
        for (self.connections.items) |connection| {
            if (!sameAddress(connection.client, from)) continue;
            if (!sameAddress(connection.peer, peer)) continue;
            return self.errorReply(message, 446, "Connection Already Exists", auth);
        }

        const id = self.newConnectionId();
        try self.connections.append(self.gpa, .{
            .id = id,
            .client = from,
            .peer = peer,
            .expires_ns = now_ns + connection_timeout_ns,
            .transaction_id = message.transaction_id,
            .request_hash = request_hash,
        });
        self.connection_requests += 1;

        // No response yet: the runtime must attempt the TCP connection and
        // then call `connectResult`.
        return .{ .connect_peer = peer, .connection_id = id };
    }

    fn handleConnectionBind(
        self: *Server,
        message: *const stun.Message,
        from: stun.SocketAddress,
        now_ns: i64,
        authenticated: Authenticated,
    ) Error!Reply {
        const id_value = message.attribute(turn.attribute_kind.connection_id) orelse
            return self.errorReply(message, 400, "Bad Request", authenticated.auth);
        if (id_value.len != 4) return self.errorReply(message, 400, "Bad Request", authenticated.auth);
        const id = std.mem.readInt(u32, id_value[0..4], .big);

        const connection_index = self.connectionIndex(id) orelse
            return self.errorReply(message, 400, "Bad Request", authenticated.auth);
        const connection = &self.connections.items[connection_index];
        if (connection.state != .pending) {
            return self.errorReply(message, 400, "Bad Request", authenticated.auth);
        }

        const allocation_index = self.allocationIndex(connection.client) orelse {
            _ = self.connections.swapRemove(connection_index);
            return self.errorReply(message, 437, "Allocation Mismatch", authenticated.auth);
        };
        const allocation = &self.allocations.items[allocation_index];
        if (!std.mem.eql(u8, allocation.username, authenticated.auth.username)) {
            return self.errorReply(message, 441, "Wrong Credentials", authenticated.auth);
        }
        // The data connection must come from a different local transport
        // address than the control connection (RFC 6062 section 4.3).
        if (sameAddress(connection.client, from)) {
            return self.errorReply(message, 400, "Bad Request", authenticated.auth);
        }

        connection.state = .bound;
        self.connections_bound += 1;

        var id_out: [4]u8 = undefined;
        std.mem.writeInt(u32, &id_out, id, .big);
        const attributes = [_]stun.AttributeInput{
            .{ .kind = turn.attribute_kind.connection_id, .value = &id_out },
        };
        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        const response = try turn.buildSuccessResponse(
            self.gpa,
            stun.method.connection_bind,
            message.transaction_id,
            &attributes,
            self.allocationAuth(allocation, &nonce_buffer, now_ns),
        );

        return .{
            .response = response,
            .bound_connection = .{ .connection_id = id, .peer = connection.peer },
        };
    }

    fn handleSend(
        self: *Server,
        message: *const stun.Message,
        from: stun.SocketAddress,
        now_ns: i64,
    ) Error!Reply {
        const index = self.allocationIndex(from) orelse return .{};
        const allocation = &self.allocations.items[index];
        if (allocation.transport != .udp) return .{};

        const peer_value = message.attribute(turn.attribute_kind.xor_peer_address) orelse return .{};
        const peer = stun.parseAddress(peer_value, message.transaction_id, true) catch return .{};
        const payload = message.attribute(turn.attribute_kind.data) orelse return .{};

        if (allocation.permissionFor(peer, now_ns) == null) {
            self.dropped += 1;
            return .{};
        }

        return .{
            .relay_index = index,
            .relay_peer = peer,
            .relay_payload = payload,
        };
    }

    fn handleChannelData(
        self: *Server,
        channel_data: turn.ChannelPayload,
        from: stun.SocketAddress,
        now_ns: i64,
    ) Error!Reply {
        const index = self.allocationIndex(from) orelse return .{};
        const allocation = &self.allocations.items[index];
        if (allocation.transport != .udp) return .{};
        const binding = allocation.channelForNumber(channel_data.channel, now_ns) orelse return .{};

        if (allocation.permissionFor(binding.peer, now_ns) == null) {
            self.dropped += 1;
            return .{};
        }

        return .{
            .relay_index = index,
            .relay_peer = binding.peer,
            .relay_payload = channel_data.payload,
        };
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    fn lookupTransaction(
        self: *const Server,
        from: stun.SocketAddress,
        message: *const stun.Message,
        request_hash: u64,
    ) TransactionLookup {
        for (self.transactions.items) |transaction| {
            if (!sameAddress(transaction.client, from)) continue;
            if (!std.mem.eql(u8, &transaction.transaction_id, &message.transaction_id)) continue;
            if (transaction.method != message.method or transaction.request_hash != request_hash) {
                return .conflict;
            }
            if (transaction.response) |response| return .{ .hit = response };
            return .pending;
        }
        return .miss;
    }

    fn rememberTransaction(
        self: *Server,
        from: stun.SocketAddress,
        message: *const stun.Message,
        request_hash: u64,
        now_ns: i64,
        reply: *const Reply,
    ) !void {
        var response_copy: ?[]u8 = null;
        errdefer if (response_copy) |bytes| self.gpa.free(bytes);
        if (reply.response) |response| response_copy = try self.gpa.dupe(u8, response);

        if (self.transactions.items.len >= max_transactions) {
            self.evictOldestTransaction();
        }
        try self.transactions.append(self.gpa, .{
            .client = from,
            .transaction_id = message.transaction_id,
            .method = message.method,
            .request_hash = request_hash,
            .expires_ns = now_ns + transaction_lifetime_ns,
            .response = response_copy,
        });
    }

    fn completeTransaction(
        self: *Server,
        from: stun.SocketAddress,
        transaction_id: [12]u8,
        request_hash: u64,
        now_ns: i64,
        response: []const u8,
    ) !void {
        const response_copy = try self.gpa.dupe(u8, response);
        errdefer self.gpa.free(response_copy);

        for (self.transactions.items) |*transaction| {
            if (!sameAddress(transaction.client, from)) continue;
            if (!std.mem.eql(u8, &transaction.transaction_id, &transaction_id)) continue;
            if (transaction.method != stun.method.connect) continue;
            if (transaction.response) |old| self.gpa.free(old);
            transaction.response = response_copy;
            return;
        }

        if (self.transactions.items.len >= max_transactions) {
            self.evictOldestTransaction();
        }
        try self.transactions.append(self.gpa, .{
            .client = from,
            .transaction_id = transaction_id,
            .method = stun.method.connect,
            .request_hash = request_hash,
            .expires_ns = now_ns + transaction_lifetime_ns,
            .response = response_copy,
        });
    }

    fn evictOldestTransaction(self: *Server) void {
        if (self.transactions.items.len == 0) return;
        var oldest: usize = 0;
        for (self.transactions.items[1..], 1..) |transaction, index| {
            if (transaction.expires_ns < self.transactions.items[oldest].expires_ns) {
                oldest = index;
            }
        }
        self.transactions.items[oldest].deinit(self.gpa);
        _ = self.transactions.swapRemove(oldest);
        self.transaction_evictions += 1;
    }

    fn addPermission(
        self: *Server,
        allocation: *Allocation,
        peer: stun.SocketAddress,
        now_ns: i64,
    ) !void {
        if (allocation.permissionFor(peer, now_ns)) |permission| {
            permission.expires_ns = now_ns + permission_lifetime_ns;
            return;
        }
        try allocation.permissions.append(self.gpa, .{
            .family = peer.family,
            .address = peer.address,
            .expires_ns = now_ns + permission_lifetime_ns,
        });
        self.permissions_added += 1;
    }

    fn withinQuota(self: *const Server, username: []const u8) bool {
        var limit: u16 = 1;
        if (self.findUser(username)) |index| limit = self.options.users[index].max_allocations;
        var count: usize = 0;
        for (self.allocations.items) |allocation| {
            if (std.mem.eql(u8, allocation.username, username)) count += 1;
        }
        return count < limit;
    }

    fn takeReservation(self: *Server, token: [8]u8, now_ns: i64) ?stun.SocketAddress {
        for (self.reservations.items, 0..) |reservation, index| {
            if (!std.mem.eql(u8, &reservation.token, &token)) continue;
            if (reservation.expires_ns <= now_ns) {
                _ = self.reservations.swapRemove(index);
                return null;
            }
            const address = reservation.address;
            _ = self.reservations.swapRemove(index);
            return address;
        }
        return null;
    }

    fn makeToken(self: *Server, relay: stun.SocketAddress) [8]u8 {
        self.token_counter += 1;
        var message: [8]u8 = undefined;
        std.mem.writeInt(u32, message[0..4], relay.port, .big);
        std.mem.writeInt(u32, message[4..8], self.token_counter, .big);
        var digest: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&digest, &message, &self.secret);
        return digest[0..8].*;
    }

    fn newConnectionId(self: *Server) u32 {
        const id = self.next_connection_id;
        self.next_connection_id +%= 1;
        if (self.next_connection_id == 0) self.next_connection_id = 1;
        return id;
    }

    fn removeConnectionsFor(self: *Server, client: stun.SocketAddress) void {
        var index: usize = 0;
        while (index < self.connections.items.len) {
            if (sameAddress(self.connections.items[index].client, client)) {
                _ = self.connections.swapRemove(index);
                continue;
            }
            index += 1;
        }
    }

    fn requestedLifetime(self: *Server, message: *const stun.Message) u32 {
        _ = self;
        const value = message.attribute(turn.attribute_kind.lifetime) orelse return turn.default_lifetime;
        if (value.len != 4) return turn.default_lifetime;
        const requested = std.mem.readInt(u32, value[0..4], .big);
        return @min(requested, max_lifetime_s);
    }

    fn requestedTransport(self: *Server, message: *const stun.Message) TransportRequest {
        _ = self;
        const value = message.attribute(turn.attribute_kind.requested_transport) orelse
            return .{ .ok = .udp };
        if (value.len != 4) return .bad_request;
        return switch (value[0]) {
            turn.transport.udp => .{ .ok = .udp },
            turn.transport.tcp => .{ .ok = .tcp },
            else => .unsupported,
        };
    }

    fn allocationAuth(
        self: *const Server,
        allocation: *const Allocation,
        nonce_buffer: *[turn.NonceIssuer.text_length]u8,
        now_ns: i64,
    ) turn.Auth {
        const nonce = self.nonces.issue(now_ns, nonce_buffer);
        return .{
            .username = allocation.username,
            .realm = self.options.realm,
            .nonce = nonce,
            .key = allocation.key,
        };
    }

    fn allocationMismatch(self: *Server, message: *const stun.Message, auth: turn.Auth) Error!Reply {
        return self.errorReply(message, 437, "Allocation Mismatch", auth);
    }

    fn errorReply(
        self: *Server,
        message: *const stun.Message,
        code: u16,
        reason: []const u8,
        auth: turn.Auth,
    ) Error!Reply {
        return .{ .response = try self.errorResponseWith(message, code, reason, auth) };
    }

    fn unauthorizedResponse(self: *Server, message: *const stun.Message, now_ns: i64) Error![]u8 {
        var nonce_buffer: [turn.NonceIssuer.text_length]u8 = undefined;
        const nonce = self.nonces.issue(now_ns, &nonce_buffer);
        var value_buffer: [160]u8 = undefined;
        const value = errorValue(401, "Unauthorized", &value_buffer);
        const attributes = [_]stun.AttributeInput{
            .{ .kind = stun.attribute_kind.error_code, .value = value },
            .{ .kind = stun.attribute_kind.realm, .value = self.options.realm },
            .{ .kind = stun.attribute_kind.nonce, .value = nonce },
        };
        return stun.buildWithOptions(self.gpa, message.method, .error_response, message.transaction_id, &attributes, .{
            .fingerprint = true,
        });
    }

    fn errorResponseWith(
        self: *Server,
        message: *const stun.Message,
        code: u16,
        reason: []const u8,
        auth: turn.Auth,
    ) Error![]u8 {
        return self.buildError(message.method, message.transaction_id, code, reason, auth);
    }

    fn buildError(
        self: *Server,
        method_value: u16,
        transaction_id: [12]u8,
        code: u16,
        reason: []const u8,
        auth: turn.Auth,
    ) Error![]u8 {
        var value_buffer: [160]u8 = undefined;
        const value = errorValue(code, reason, &value_buffer);
        const attributes = [_]stun.AttributeInput{
            .{ .kind = stun.attribute_kind.error_code, .value = value },
            .{ .kind = stun.attribute_kind.realm, .value = auth.realm },
            .{ .kind = stun.attribute_kind.nonce, .value = auth.nonce },
        };
        return stun.buildWithOptions(self.gpa, method_value, .error_response, transaction_id, &attributes, .{
            .integrity_key = auth.key[0..],
            .fingerprint = true,
        });
    }
};

fn transactionHash(raw: []const u8) u64 {
    return std.hash.Wyhash.hash(0, raw);
}

fn errorValue(code: u16, reason: []const u8, buffer: *[160]u8) []const u8 {
    buffer[0] = 0;
    buffer[1] = 0;
    buffer[2] = @intCast(code / 100);
    buffer[3] = @intCast(code % 100);
    @memcpy(buffer[4..][0..reason.len], reason);
    return buffer[0 .. 4 + reason.len];
}

pub fn sameAddress(left: stun.SocketAddress, right: stun.SocketAddress) bool {
    return left.port == right.port and left.family == right.family and
        std.mem.eql(u8, &left.address, &right.address);
}

fn ipv4(bytes: [4]u8, port: u16) stun.SocketAddress {
    var address: [16]u8 = @splat(0);
    @memcpy(address[0..4], &bytes);
    return .{ .family = .ipv4, .port = port, .address = address };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_realm = "example.org";
const test_user = "alice";
const test_password = "secret";
const test_secret: [32]u8 = @splat(0x5a);

const test_users = [_]turn.User{
    .{ .username = test_user, .password = test_password, .max_allocations = 4 },
    .{ .username = "bob", .password = "bob-secret" },
};

fn testOptions() Options {
    return .{ .realm = test_realm, .users = &test_users };
}

fn testServer(gpa: std.mem.Allocator) Server {
    return Server.initWithSecret(gpa, testOptions(), test_secret);
}

fn testAuth(server: *Server, username: []const u8, password: []const u8, now_ns: i64, nonce: *Nonce) turn.Auth {
    nonce.* = server.currentNonce(now_ns);
    return turn.authForKey(username, test_realm, nonce.slice(), password);
}

test "allocate replays its transaction and rejects a new one with 437" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);

    const client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const request = try turn.buildAllocateRequest(gpa, @splat(7), auth);
    defer gpa.free(request);

    var reply = try server.handle(request, client, 0, .{ .primary = relay });
    defer reply.deinit(gpa);
    const response = reply.response orelse return error.TestUnexpectedResult;
    const original_response = try gpa.dupe(u8, response);
    defer gpa.free(original_response);

    const allocation = try turn.parseAllocateResponse(gpa, response, auth.key[0..]);
    try std.testing.expectEqual(@as(u16, 50000), allocation.relayed.port);
    try std.testing.expectEqual(@as(u32, turn.default_lifetime), allocation.lifetime);
    try std.testing.expectEqual(@as(usize, 1), server.allocations.items.len);
    try std.testing.expectEqual(@as(usize, 1), server.relay_requests);

    // Retransmitting the same transaction replays the original success bytes
    // and does not renew or replace the allocation.
    const replay = try server.handle(request, client, 1_000_000_000, .{ .primary = ipv4(.{ 127, 0, 0, 1 }, 50002) });
    defer gpa.free(replay.response.?);
    try std.testing.expectEqualSlices(u8, original_response, replay.response.?);
    try std.testing.expectEqual(@as(usize, 1), server.allocations.items.len);
    try std.testing.expectEqual(@as(usize, 1), server.relay_requests);
    try std.testing.expectEqual(@as(u16, 50000), server.allocations.items[0].relay.port);

    // A new Allocate transaction on the occupied 5-tuple is an Allocation
    // Mismatch, not an implicit Refresh.
    const new_transaction = try turn.buildAllocateRequest(gpa, @splat(8), auth);
    defer gpa.free(new_transaction);
    var mismatch = try server.handle(new_transaction, client, 2_000_000_000, .{ .primary = relay });
    defer mismatch.deinit(gpa);
    const mismatch_error = try turn.parseErrorCode(gpa, mismatch.response.?);
    try std.testing.expectEqual(@as(u16, 437), mismatch_error.code);
    try std.testing.expectEqual(@as(usize, 1), server.allocations.items.len);
    try std.testing.expectEqual(@as(usize, 1), server.relay_requests);
}

test "channel bind requires a permission and relays both ways" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);

    const client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const peer = ipv4(.{ 127, 0, 0, 1 }, 41000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const allocate = try turn.buildAllocateRequest(gpa, @splat(1), auth);
    defer gpa.free(allocate);
    var allocate_reply = try server.handle(allocate, client, 0, .{ .primary = relay });
    allocate_reply.deinit(gpa);

    // Binding before the permission exists is forbidden.
    const early_bind = try turn.buildChannelBindRequest(gpa, @splat(2), 0x4001, peer, auth);
    defer gpa.free(early_bind);
    var early_reply = try server.handle(early_bind, client, 0, .{ .primary = relay });
    defer early_reply.deinit(gpa);
    const early_error = try turn.parseErrorCode(gpa, early_reply.response.?);
    try std.testing.expectEqual(@as(u16, 403), early_error.code);

    const permission = try turn.buildCreatePermissionRequest(gpa, @splat(3), &[_]stun.SocketAddress{peer}, auth);
    defer gpa.free(permission);
    var permission_reply = try server.handle(permission, client, 0, .{ .primary = relay });
    defer permission_reply.deinit(gpa);
    try turn.expectSuccess(gpa, permission_reply.response.?, stun.method.create_permission, auth.key[0..]);

    const bind = try turn.buildChannelBindRequest(gpa, @splat(4), 0x4001, peer, auth);
    defer gpa.free(bind);
    var bind_reply = try server.handle(bind, client, 0, .{ .primary = relay });
    defer bind_reply.deinit(gpa);
    try turn.expectSuccess(gpa, bind_reply.response.?, stun.method.channel_bind, auth.key[0..]);
    try std.testing.expectEqual(@as(usize, 1), server.channels_bound);

    // Client -> peer through ChannelData.
    const channel_data = try turn.buildChannelData(gpa, 0x4001, "hello peer");
    defer gpa.free(channel_data);
    var outbound = try server.handle(channel_data, client, 0, .{ .primary = relay });
    defer outbound.deinit(gpa);
    try std.testing.expectEqual(@as(?usize, 0), outbound.relay_index);
    try std.testing.expectEqual(@as(u16, 41000), outbound.relay_peer.port);
    try std.testing.expectEqualStrings("hello peer", outbound.relay_payload);

    // Peer -> client arrives on the relay socket and becomes ChannelData.
    const inbound = (try server.peerData(0, peer, "hello client", 0)).?;
    var inbound_reply = inbound;
    defer inbound_reply.deinit(gpa);
    const parsed = turn.parseChannelData(inbound_reply.client_payload.?).?;
    try std.testing.expectEqual(@as(u16, 0x4001), parsed.channel);
    try std.testing.expectEqualStrings("hello client", parsed.payload);
}

test "send indications need a permission and otherwise produce a data indication" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);

    const client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const peer = ipv4(.{ 127, 0, 0, 1 }, 41000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const allocate = try turn.buildAllocateRequest(gpa, @splat(11), auth);
    defer gpa.free(allocate);
    var allocate_reply = try server.handle(allocate, client, 0, .{ .primary = relay });
    allocate_reply.deinit(gpa);

    const send = try turn.buildSendIndication(gpa, @splat(12), peer, "ping", auth);
    defer gpa.free(send);

    // No permission yet: the indication is dropped (no error response).
    var dropped = try server.handle(send, client, 0, .{ .primary = relay });
    defer dropped.deinit(gpa);
    try std.testing.expect(dropped.relay_index == null);
    try std.testing.expectEqual(@as(usize, 1), server.dropped);

    const permission = try turn.buildCreatePermissionRequest(gpa, @splat(13), &[_]stun.SocketAddress{peer}, auth);
    defer gpa.free(permission);
    var permission_reply = try server.handle(permission, client, 0, .{ .primary = relay });
    permission_reply.deinit(gpa);

    var relayed = try server.handle(send, client, 0, .{ .primary = relay });
    defer relayed.deinit(gpa);
    try std.testing.expectEqual(@as(?usize, 0), relayed.relay_index);
    try std.testing.expectEqualStrings("ping", relayed.relay_payload);

    // Without a channel binding, peer traffic goes back as a Data indication.
    const inbound = (try server.peerData(0, peer, "pong", 0)).?;
    var inbound_reply = inbound;
    defer inbound_reply.deinit(gpa);
    const indication = try turn.parseDataIndication(gpa, inbound_reply.client_payload.?, auth.key[0..]);
    try std.testing.expectEqual(@as(u16, 41000), indication.peer.port);
    try std.testing.expectEqualStrings("pong", indication.payload);
}

test "permissions, channel bindings and allocations expire" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);

    const client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const peer = ipv4(.{ 127, 0, 0, 1 }, 41000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const allocate = try turn.buildAllocateRequest(gpa, @splat(21), auth);
    defer gpa.free(allocate);
    var allocate_reply = try server.handle(allocate, client, 0, .{ .primary = relay });
    allocate_reply.deinit(gpa);

    const permission = try turn.buildCreatePermissionRequest(gpa, @splat(22), &[_]stun.SocketAddress{peer}, auth);
    defer gpa.free(permission);
    var permission_reply = try server.handle(permission, client, 0, .{ .primary = relay });
    permission_reply.deinit(gpa);

    const bind = try turn.buildChannelBindRequest(gpa, @splat(23), 0x4002, peer, auth);
    defer gpa.free(bind);
    var bind_reply = try server.handle(bind, client, 0, .{ .primary = relay });
    bind_reply.deinit(gpa);

    // Just inside the permission lifetime: still forwarded.
    if (try server.peerData(0, peer, "still here", permission_lifetime_ns - 1)) |reply_value| {
        var reply = reply_value;
        reply.deinit(gpa);
    } else {
        return error.TestUnexpectedResult;
    }

    // Past 300 s the permission is gone and peer traffic is dropped.
    try std.testing.expect((try server.peerData(0, peer, "too late", permission_lifetime_ns + 1)) == null);

    // ChannelData is dropped as well because the permission expired.
    const channel_data = try turn.buildChannelData(gpa, 0x4002, "nope");
    defer gpa.free(channel_data);
    var expired_out = try server.handle(channel_data, client, permission_lifetime_ns + 2, .{ .primary = relay });
    defer expired_out.deinit(gpa);
    try std.testing.expect(expired_out.relay_index == null);

    // Past the allocation lifetime the allocation disappears.
    var expired = try server.handle(channel_data, client, @as(i64, turn.default_lifetime + 1) * std.time.ns_per_s, .{ .primary = relay });
    defer expired.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), server.allocations.items.len);
    try std.testing.expect(server.expired >= 1);
}

test "requests without integrity get 401 and unknown allocations get 437" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    const client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const unauthenticated = try turn.buildRefreshRequest(gpa, @splat(31), 600, null);
    defer gpa.free(unauthenticated);
    var unauthorized = try server.handle(unauthenticated, client, 0, .{ .primary = relay });
    defer unauthorized.deinit(gpa);
    const unauthorized_code = try turn.parseErrorCode(gpa, unauthorized.response.?);
    try std.testing.expectEqual(@as(u16, 401), unauthorized_code.code);

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);
    const refresh = try turn.buildRefreshRequest(gpa, @splat(32), 600, auth);
    defer gpa.free(refresh);
    var missing = try server.handle(refresh, client, 0, .{ .primary = relay });
    defer missing.deinit(gpa);
    const missing_code = try turn.parseErrorCode(gpa, missing.response.?);
    try std.testing.expectEqual(@as(u16, 437), missing_code.code);
}

test "stale nonce gets 438 and the retry succeeds" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    const client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    var old_nonce: Nonce = undefined;
    const old_auth = testAuth(&server, test_user, test_password, 0, &old_nonce);
    const request = try turn.buildAllocateRequest(gpa, @splat(41), old_auth);
    defer gpa.free(request);

    // One second past the ten-minute nonce lifetime.
    const late_ns = server.options.nonce_lifetime_ns + std.time.ns_per_s;
    var stale = try server.handle(request, client, late_ns, .{ .primary = relay });
    defer stale.deinit(gpa);
    const stale_code = try turn.parseErrorCode(gpa, stale.response.?);
    try std.testing.expectEqual(@as(u16, 438), stale_code.code);
    try std.testing.expectEqual(@as(usize, 1), server.stale_nonces);

    // The 438 carries a fresh nonce; the client retries with it.
    var parsed = try stun.parse(gpa, stale.response.?);
    defer parsed.deinit(gpa);
    const fresh_nonce_value = parsed.attribute(stun.attribute_kind.nonce).?;
    try std.testing.expect(!std.mem.eql(u8, fresh_nonce_value, old_nonce.slice()));

    const fresh_auth = turn.authForKey(test_user, test_realm, fresh_nonce_value, test_password);
    const retry = try turn.buildAllocateRequest(gpa, @splat(42), fresh_auth);
    defer gpa.free(retry);
    var ok = try server.handle(retry, client, late_ns, .{ .primary = relay });
    defer ok.deinit(gpa);
    try turn.expectSuccess(gpa, ok.response.?, stun.method.allocate, fresh_auth.key[0..]);
}

test "two users have separate allocations and 441 protects ownership" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var alice_nonce: Nonce = undefined;
    var bob_nonce: Nonce = undefined;
    const alice = testAuth(&server, test_user, test_password, 0, &alice_nonce);
    const bob = testAuth(&server, "bob", "bob-secret", 0, &bob_nonce);

    const alice_client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const bob_client = ipv4(.{ 127, 0, 0, 1 }, 40001);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const alice_allocate = try turn.buildAllocateRequest(gpa, @splat(51), alice);
    defer gpa.free(alice_allocate);
    var alice_reply = try server.handle(alice_allocate, alice_client, 0, .{ .primary = relay });
    alice_reply.deinit(gpa);

    const bob_allocate = try turn.buildAllocateRequest(gpa, @splat(52), bob);
    defer gpa.free(bob_allocate);
    var bob_reply = try server.handle(bob_allocate, bob_client, 0, .{ .primary = relay });
    bob_reply.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), server.allocations.items.len);

    // Bob tries to refresh Alice's allocation from her 5-tuple.
    const hijack = try turn.buildRefreshRequest(gpa, @splat(53), 600, bob);
    defer gpa.free(hijack);
    var hijack_reply = try server.handle(hijack, alice_client, 0, .{ .primary = relay });
    defer hijack_reply.deinit(gpa);
    const hijack_code = try turn.parseErrorCode(gpa, hijack_reply.response.?);
    try std.testing.expectEqual(@as(u16, 441), hijack_code.code);

    // Bob's quota is one allocation, so a second 5-tuple gets 486.
    const extra_client = ipv4(.{ 127, 0, 0, 1 }, 40002);
    const extra = try turn.buildAllocateRequest(gpa, @splat(54), bob);
    defer gpa.free(extra);
    var extra_reply = try server.handle(extra, extra_client, 0, .{ .primary = ipv4(.{ 127, 0, 0, 1 }, 50002) });
    defer extra_reply.deinit(gpa);
    const extra_code = try turn.parseErrorCode(gpa, extra_reply.response.?);
    try std.testing.expectEqual(@as(u16, 486), extra_code.code);
}

test "EVEN-PORT reserves the next port for a reservation token" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);

    const client = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const even_relay = ipv4(.{ 127, 0, 0, 1 }, 50000);
    const odd_relay = ipv4(.{ 127, 0, 0, 1 }, 50001);

    // R=1: 50000 plus a reservation for 50001.
    const reserve = try turn.buildAllocateRequestWith(gpa, @splat(61), auth, .{
        .even_port = true,
    });
    defer gpa.free(reserve);
    var reserve_reply = try server.handle(reserve, client, 0, .{
        .primary = even_relay,
        .reserved = odd_relay,
    });
    defer reserve_reply.deinit(gpa);
    const allocation = try turn.parseAllocateResponse(gpa, reserve_reply.response.?, auth.key[0..]);
    try std.testing.expectEqual(@as(u16, 50000), allocation.relayed.port);
    const token = allocation.reservation_token orelse return error.TestUnexpectedResult;

    // A second client consumes the token and gets the odd port.
    const second_client = ipv4(.{ 127, 0, 0, 1 }, 40001);
    const use = try turn.buildAllocateRequestWith(gpa, @splat(62), auth, .{
        .reservation_token = token,
    });
    defer gpa.free(use);
    var use_reply = try server.handle(use, second_client, 0, .{ .primary = ipv4(.{ 127, 0, 0, 1 }, 50004) });
    defer use_reply.deinit(gpa);
    const second = try turn.parseAllocateResponse(gpa, use_reply.response.?, auth.key[0..]);
    try std.testing.expectEqual(@as(u16, 50001), second.relayed.port);

    // An odd primary port cannot satisfy a plain EVEN-PORT request.
    const third_client = ipv4(.{ 127, 0, 0, 1 }, 40002);
    const even_only = try turn.buildAllocateRequestWith(gpa, @splat(63), auth, .{ .even_port = false });
    defer gpa.free(even_only);
    var odd_reply = try server.handle(even_only, third_client, 0, .{ .primary = ipv4(.{ 127, 0, 0, 1 }, 50003) });
    defer odd_reply.deinit(gpa);
    const odd_code = try turn.parseErrorCode(gpa, odd_reply.response.?);
    try std.testing.expectEqual(@as(u16, 508), odd_code.code);
}

test "TCP allocation: Connect, ConnectionBind and error paths" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);

    const control = ipv4(.{ 127, 0, 0, 1 }, 40000);
    const data_connection = ipv4(.{ 127, 0, 0, 1 }, 40005);
    const peer = ipv4(.{ 127, 0, 0, 1 }, 41000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    // A UDP allocation cannot be used with Connect.
    const udp_allocate = try turn.buildAllocateRequest(gpa, @splat(71), auth);
    defer gpa.free(udp_allocate);
    var udp_reply = try server.handle(udp_allocate, control, 0, .{ .primary = relay });
    udp_reply.deinit(gpa);

    const udp_connect = try turn.buildConnectRequest(gpa, @splat(72), peer, auth);
    defer gpa.free(udp_connect);
    var udp_connect_reply = try server.handle(udp_connect, control, 0, .{ .primary = relay });
    defer udp_connect_reply.deinit(gpa);
    const udp_code = try turn.parseErrorCode(gpa, udp_connect_reply.response.?);
    try std.testing.expectEqual(@as(u16, 437), udp_code.code);

    // Re-allocate the same 5-tuple as TCP is a transport change: 437.
    const tcp_allocate = try turn.buildAllocateRequestWith(gpa, @splat(73), auth, .{
        .transport_protocol = turn.transport.tcp,
    });
    defer gpa.free(tcp_allocate);
    var change_reply = try server.handle(tcp_allocate, control, 0, .{ .primary = relay });
    defer change_reply.deinit(gpa);
    const change_code = try turn.parseErrorCode(gpa, change_reply.response.?);
    try std.testing.expectEqual(@as(u16, 437), change_code.code);

    // A fresh client gets a TCP allocation.
    const tcp_client = ipv4(.{ 127, 0, 0, 1 }, 40100);
    var tcp_nonce: Nonce = undefined;
    const tcp_auth = testAuth(&server, test_user, test_password, 0, &tcp_nonce);
    var tcp_reply = try server.handle(tcp_allocate, tcp_client, 0, .{ .primary = relay });
    defer tcp_reply.deinit(gpa);
    try turn.expectSuccess(gpa, tcp_reply.response.?, stun.method.allocate, tcp_auth.key[0..]);
    const tcp_index = server.allocationIndex(tcp_client) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Transport.tcp, server.allocations.items[tcp_index].transport);

    const connect = try turn.buildConnectRequest(gpa, @splat(74), peer, tcp_auth);
    defer gpa.free(connect);
    var connect_reply = try server.handle(connect, tcp_client, 0, .{ .primary = relay });
    defer connect_reply.deinit(gpa);
    const connection_id = connect_reply.connection_id orelse return error.TestUnexpectedResult;
    try std.testing.expect(connect_reply.connect_peer != null);
    try std.testing.expect(connect_reply.response == null);

    // A duplicate Connect for the same peer is 446.
    const duplicate = try turn.buildConnectRequest(gpa, @splat(75), peer, tcp_auth);
    defer gpa.free(duplicate);
    var duplicate_reply = try server.handle(duplicate, tcp_client, 0, .{ .primary = relay });
    defer duplicate_reply.deinit(gpa);
    const duplicate_code = try turn.parseErrorCode(gpa, duplicate_reply.response.?);
    try std.testing.expectEqual(@as(u16, 446), duplicate_code.code);

    // The runtime reports a successful TCP connect; the response carries the id.
    const success = try server.connectResult(connection_id, 0, true);
    defer gpa.free(success);
    const connect_result = try turn.parseConnectResponse(gpa, success, tcp_auth.key[0..]);
    try std.testing.expectEqual(connection_id, connect_result.connection_id);
    try std.testing.expectEqual(@as(u16, 41000), connect_result.peer.?.port);

    // Binding from the control 5-tuple is rejected.
    const wrong_bind = try turn.buildConnectionBindRequest(gpa, @splat(76), connection_id, tcp_auth);
    defer gpa.free(wrong_bind);
    var wrong_reply = try server.handle(wrong_bind, tcp_client, 0, .{ .primary = relay });
    defer wrong_reply.deinit(gpa);
    const wrong_code = try turn.parseErrorCode(gpa, wrong_reply.response.?);
    try std.testing.expectEqual(@as(u16, 400), wrong_code.code);

    // The data connection binds and tells the caller which peer to relay to.
    const bind = try turn.buildConnectionBindRequest(gpa, @splat(77), connection_id, tcp_auth);
    defer gpa.free(bind);
    var bind_reply = try server.handle(bind, data_connection, 0, .{ .primary = relay });
    defer bind_reply.deinit(gpa);
    try turn.expectSuccess(gpa, bind_reply.response.?, stun.method.connection_bind, tcp_auth.key[0..]);
    try std.testing.expectEqual(@as(u32, connection_id), bind_reply.bound_connection.?.connection_id);
    try std.testing.expectEqual(@as(u16, 41000), bind_reply.bound_connection.?.peer.port);
    const bound_index = server.connectionIndex(connection_id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ConnectionState.bound, server.connections.items[bound_index].state);

    // A second bind of the same id is no longer pending.
    const rebind = try turn.buildConnectionBindRequest(gpa, @splat(78), connection_id, tcp_auth);
    defer gpa.free(rebind);
    var rebind_reply = try server.handle(rebind, data_connection, 0, .{ .primary = relay });
    defer rebind_reply.deinit(gpa);
    const rebind_code = try turn.parseErrorCode(gpa, rebind_reply.response.?);
    try std.testing.expectEqual(@as(u16, 400), rebind_code.code);
}

test "TCP connect failure produces 447 and unsupported transports get 442" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);

    const client = ipv4(.{ 127, 0, 0, 1 }, 40200);
    const peer = ipv4(.{ 127, 0, 0, 1 }, 41000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const allocate = try turn.buildAllocateRequestWith(gpa, @splat(81), auth, .{
        .transport_protocol = turn.transport.tcp,
    });
    defer gpa.free(allocate);
    var allocate_reply = try server.handle(allocate, client, 0, .{ .primary = relay });
    defer allocate_reply.deinit(gpa);
    try turn.expectSuccess(gpa, allocate_reply.response.?, stun.method.allocate, auth.key[0..]);

    const connect = try turn.buildConnectRequest(gpa, @splat(82), peer, auth);
    defer gpa.free(connect);
    var connect_reply = try server.handle(connect, client, 0, .{ .primary = relay });
    defer connect_reply.deinit(gpa);
    const id = connect_reply.connection_id orelse return error.TestUnexpectedResult;

    const failure = try server.connectResult(id, 0, false);
    defer gpa.free(failure);
    const failure_code = try turn.parseErrorCode(gpa, failure);
    try std.testing.expectEqual(@as(u16, 447), failure_code.code);
    try std.testing.expectEqual(@as(usize, 0), server.connections.items.len);

    // Unsupported REQUESTED-TRANSPORT values are 442.
    const other_client = ipv4(.{ 127, 0, 0, 1 }, 40201);
    var other_nonce: Nonce = undefined;
    const other_auth = testAuth(&server, test_user, test_password, 0, &other_nonce);
    const unsupported = try turn.buildAllocateRequestWith(gpa, @splat(83), other_auth, .{
        .transport_protocol = 33,
    });
    defer gpa.free(unsupported);
    var unsupported_reply = try server.handle(unsupported, other_client, 0, .{ .primary = relay });
    defer unsupported_reply.deinit(gpa);
    const unsupported_code = try turn.parseErrorCode(gpa, unsupported_reply.response.?);
    try std.testing.expectEqual(@as(u16, 442), unsupported_code.code);
}

test "incoming peer yields a ConnectionAttempt indication" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);
    const client = ipv4(.{ 127, 0, 0, 1 }, 40300);
    const peer = ipv4(.{ 127, 0, 0, 1 }, 41000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const allocate = try turn.buildAllocateRequestWith(gpa, @splat(91), auth, .{
        .transport_protocol = turn.transport.tcp,
    });
    defer gpa.free(allocate);
    var allocate_reply = try server.handle(allocate, client, 0, .{ .primary = relay });
    allocate_reply.deinit(gpa);

    // RFC 6062 section 5.3: without a permission the peer is refused.
    try std.testing.expect((try server.incomingPeer(client, peer, 0)) == null);

    const permission = try turn.buildCreatePermissionRequest(gpa, @splat(92), &[_]stun.SocketAddress{peer}, auth);
    defer gpa.free(permission);
    var permission_reply = try server.handle(permission, client, 0, .{ .primary = relay });
    permission_reply.deinit(gpa);

    const indication = (try server.incomingPeer(client, peer, 0)).?;
    defer gpa.free(indication);
    const event = try turn.parseConnectionAttempt(gpa, indication, auth.key[0..]);
    try std.testing.expectEqual(@as(u16, 41000), event.peer.port);

    const data_connection = ipv4(.{ 127, 0, 0, 1 }, 40305);
    const bind = try turn.buildConnectionBindRequest(gpa, @splat(93), event.connection_id, auth);
    defer gpa.free(bind);
    var bind_reply = try server.handle(bind, data_connection, 0, .{ .primary = relay });
    defer bind_reply.deinit(gpa);
    try turn.expectSuccess(gpa, bind_reply.response.?, stun.method.connection_bind, auth.key[0..]);
    try std.testing.expect(bind_reply.bound_connection != null);
}

test "non-Allocate transactions replay without repeating side effects" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);
    const client = ipv4(.{ 127, 0, 0, 1 }, 40400);
    const peer = ipv4(.{ 127, 0, 0, 1 }, 41000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const allocate = try turn.buildAllocateRequest(gpa, @splat(101), auth);
    defer gpa.free(allocate);
    var allocate_reply = try server.handle(allocate, client, 0, .{ .primary = relay });
    defer allocate_reply.deinit(gpa);

    const permission = try turn.buildCreatePermissionRequest(gpa, @splat(102), &[_]stun.SocketAddress{peer}, auth);
    defer gpa.free(permission);
    var permission_reply = try server.handle(permission, client, 0, .{ .primary = relay });
    defer permission_reply.deinit(gpa);
    const original = try gpa.dupe(u8, permission_reply.response.?);
    defer gpa.free(original);
    const original_expiry = server.allocations.items[0].permissions.items[0].expires_ns;

    const replay_time = 10 * std.time.ns_per_s;
    var replay = try server.handle(permission, client, replay_time, .{ .primary = relay });
    defer replay.deinit(gpa);
    try std.testing.expectEqualSlices(u8, original, replay.response.?);
    try std.testing.expectEqual(original_expiry, server.allocations.items[0].permissions.items[0].expires_ns);
    try std.testing.expectEqual(@as(usize, 1), server.permissions_added);
    try std.testing.expectEqual(@as(usize, 1), server.transaction_replays);

    // Once the 40-second cache window expires, the request is processed again.
    var reprocessed = try server.handle(
        permission,
        client,
        transaction_lifetime_ns,
        .{ .primary = relay },
    );
    defer reprocessed.deinit(gpa);
    try std.testing.expect(reprocessed.response != null);
    try std.testing.expectEqual(
        transaction_lifetime_ns + permission_lifetime_ns,
        server.allocations.items[0].permissions.items[0].expires_ns,
    );
    try std.testing.expectEqual(@as(usize, 1), server.transaction_replays);
}

test "transaction replay survives allocation deletion after Refresh zero" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);
    const client = ipv4(.{ 127, 0, 0, 1 }, 40410);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const allocate = try turn.buildAllocateRequest(gpa, @splat(111), auth);
    defer gpa.free(allocate);
    var allocate_reply = try server.handle(allocate, client, 0, .{ .primary = relay });
    defer allocate_reply.deinit(gpa);

    const refresh = try turn.buildRefreshRequest(gpa, @splat(112), 0, auth);
    defer gpa.free(refresh);
    var first = try server.handle(refresh, client, 0, .{ .primary = relay });
    defer first.deinit(gpa);
    const original = try gpa.dupe(u8, first.response.?);
    defer gpa.free(original);
    try std.testing.expectEqual(@as(usize, 0), server.allocations.items.len);

    var replay = try server.handle(refresh, client, std.time.ns_per_s, .{ .primary = relay });
    defer replay.deinit(gpa);
    try std.testing.expectEqualSlices(u8, original, replay.response.?);
    try std.testing.expectEqual(@as(usize, 0), server.allocations.items.len);
    try std.testing.expectEqual(@as(usize, 1), server.transaction_replays);
}

test "pending and completed Connect transactions replay" {
    const gpa = std.testing.allocator;
    var server = testServer(gpa);
    defer server.deinit();

    var nonce: Nonce = undefined;
    const auth = testAuth(&server, test_user, test_password, 0, &nonce);
    const client = ipv4(.{ 127, 0, 0, 1 }, 40420);
    const peer = ipv4(.{ 127, 0, 0, 1 }, 41000);
    const relay = ipv4(.{ 127, 0, 0, 1 }, 50000);

    const allocate = try turn.buildAllocateRequestWith(gpa, @splat(121), auth, .{
        .transport_protocol = turn.transport.tcp,
    });
    defer gpa.free(allocate);
    var allocate_reply = try server.handle(allocate, client, 0, .{ .primary = relay });
    defer allocate_reply.deinit(gpa);

    const connect = try turn.buildConnectRequest(gpa, @splat(122), peer, auth);
    defer gpa.free(connect);
    var first = try server.handle(connect, client, 0, .{ .primary = relay });
    defer first.deinit(gpa);
    const connection_id = first.connection_id orelse return error.TestUnexpectedResult;
    try std.testing.expect(first.response == null);
    try std.testing.expectEqual(@as(usize, 1), server.connection_requests);

    // A retransmission while the TCP connect is pending must not open a
    // second connection or turn into a duplicate 446.
    var pending_replay = try server.handle(connect, client, std.time.ns_per_s, .{ .primary = relay });
    defer pending_replay.deinit(gpa);
    try std.testing.expect(pending_replay.response == null);
    try std.testing.expect(pending_replay.connect_peer == null);
    try std.testing.expectEqual(@as(usize, 1), server.connection_requests);
    try std.testing.expectEqual(@as(usize, 1), server.connections.items.len);

    const completed = try server.connectResult(connection_id, 2 * std.time.ns_per_s, true);
    defer gpa.free(completed);
    var completed_replay = try server.handle(connect, client, 3 * std.time.ns_per_s, .{ .primary = relay });
    defer completed_replay.deinit(gpa);
    try std.testing.expectEqualSlices(u8, completed, completed_replay.response.?);
    try std.testing.expect(completed_replay.connect_peer == null);
    try std.testing.expectEqual(@as(usize, 2), server.transaction_replays);

    const duplicate = try turn.buildConnectRequest(gpa, @splat(123), peer, auth);
    defer gpa.free(duplicate);
    var duplicate_reply = try server.handle(duplicate, client, 4 * std.time.ns_per_s, .{ .primary = relay });
    defer duplicate_reply.deinit(gpa);
    const duplicate_code = try turn.parseErrorCode(gpa, duplicate_reply.response.?);
    try std.testing.expectEqual(@as(u16, 446), duplicate_code.code);
}

test "nonce issuer accepts fresh values and rejects tampering" {
    const issuer = turn.NonceIssuer{ .secret = test_secret, .lifetime_ns = 10 * std.time.ns_per_s };
    var buffer: [turn.NonceIssuer.text_length]u8 = undefined;
    const text = issuer.issue(5 * std.time.ns_per_s, &buffer);

    try std.testing.expectEqual(turn.NonceStatus.valid, issuer.status(text, 6 * std.time.ns_per_s));
    try std.testing.expectEqual(turn.NonceStatus.stale, issuer.status(text, 20 * std.time.ns_per_s));
    try std.testing.expectEqual(turn.NonceStatus.malformed, issuer.status("short", 0));

    var tampered: [turn.NonceIssuer.text_length]u8 = undefined;
    @memcpy(tampered[0..], text);
    tampered[tampered.len - 1] = if (tampered[tampered.len - 1] == '0') '1' else '0';
    try std.testing.expectEqual(turn.NonceStatus.malformed, issuer.status(tampered[0..], 6 * std.time.ns_per_s));
}
