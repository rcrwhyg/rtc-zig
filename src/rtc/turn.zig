//! TURN messages and ChannelData framing (RFC 5766), plus the RFC 6062
//! Connect/ConnectionBind messages.
//!
//! Built on the STUN codec: TURN reuses the STUN header, attributes,
//! MESSAGE-INTEGRITY and FINGERPRINT. Implemented here are the Allocate,
//! Refresh, CreatePermission, ChannelBind, Send and Data messages, the
//! ChannelData framing, the port-selection attributes (EVEN-PORT and
//! RESERVATION-TOKEN), stateless nonce issuing/validation, and the TCP
//! connection messages.
//!
//! Not implemented here: the relay state machine lives in `turn_server.zig`,
//! which handles allocation, permissions, channel bindings, users, quotas,
//! reservations and TCP connections. `ch07/08_turn` uses a simulated server;
//! `ch07/22_turn_relay` runs the real one over UDP, `ch07/26_turn_auth` covers
//! credentials/quotas/EVEN-PORT and `ch07/27_turn_tcp` runs RFC 6062 over
//! loopback TCP.

const std = @import("std");
const stun = @import("stun.zig");

pub const Error = stun.Error || error{InvalidChannel};

pub const attribute_kind = struct {
    pub const channel_number: u16 = 0x000C;
    pub const lifetime: u16 = 0x000D;
    pub const xor_peer_address: u16 = 0x0012;
    pub const data: u16 = 0x0013;
    pub const xor_relayed_address: u16 = 0x0016;
    pub const even_port: u16 = 0x0018;
    pub const requested_transport: u16 = 0x0019;
    pub const reservation_token: u16 = 0x0022;
    /// RFC 6062.
    pub const connection_id: u16 = 0x002A;
};

pub const transport = struct {
    pub const udp: u8 = 17;
    pub const tcp: u8 = 6;
};

pub const channel_number = struct {
    pub const min: u16 = 0x4000;
    /// RFC 8656 section 14.4 / RFC 7983 demultiplexing rules. Values above
    /// 0x4FFF are reserved and must not be used as TURN channels.
    pub const max: u16 = 0x4FFF;
};

pub const default_lifetime: u32 = 600;

/// RFC 5766 section 14.6: the EVEN-PORT value is one byte whose most
/// significant bit is the R (reserve) flag.
pub const even_port_reserve_flag: u8 = 0x80;

// ---------------------------------------------------------------------------
// Credentials and nonces
// ---------------------------------------------------------------------------

/// Long-term credentials. `key` is MD5(username ":" realm ":" password), the
/// value TURN uses for MESSAGE-INTEGRITY.
pub const Auth = struct {
    username: []const u8,
    realm: []const u8,
    nonce: []const u8,
    key: [16]u8,
};

pub fn authForKey(username: []const u8, realm: []const u8, nonce: []const u8, password: []const u8) Auth {
    return .{
        .username = username,
        .realm = realm,
        .nonce = nonce,
        .key = stun.longTermKey(username, realm, password),
    };
}

pub const User = struct {
    username: []const u8,
    password: []const u8,
    /// RFC 5766 section 6.2 allows a per-username allocation quota.
    max_allocations: u16 = 1,

    /// The long-term key: MD5(username ":" realm ":" password).
    pub fn key(self: *const User, realm: []const u8) [16]u8 {
        return stun.longTermKey(self.username, realm, self.password);
    }
};

pub const NonceStatus = enum { valid, stale, malformed };

/// Validation result for a client nonce (RFC 5389 section 10.2).
pub const NonceIssuer = struct {
    pub const secret_length = 32;
    pub const text_length = 24;

    secret: [secret_length]u8,
    lifetime_ns: i64,

    pub fn init(io: std.Io, lifetime_ns: i64) std.Io.RandomSecureError!NonceIssuer {
        var secret: [secret_length]u8 = undefined;
        try io.randomSecure(secret[0..]);
        return .{ .secret = secret, .lifetime_ns = lifetime_ns };
    }

    /// Encodes the issue time and a truncated HMAC into 24 hex characters.
    /// The value is opaque to the client and unforgeable without the secret;
    /// the server keeps no per-nonce state.
    pub fn issue(self: *const NonceIssuer, now_ns: i64, buffer: *[text_length]u8) []const u8 {
        const seconds = secondsSince(now_ns);
        var seconds_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &seconds_bytes, seconds, .big);
        var mac_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &mac_bytes, self.mac(seconds), .big);
        @memcpy(buffer[0..8], &std.fmt.bytesToHex(seconds_bytes, .lower));
        @memcpy(buffer[8..24], &std.fmt.bytesToHex(mac_bytes, .lower));
        return buffer[0..];
    }

    pub fn status(self: *const NonceIssuer, nonce: []const u8, now_ns: i64) NonceStatus {
        if (nonce.len != text_length) return .malformed;
        const seconds = std.fmt.parseInt(u32, nonce[0..8], 16) catch return .malformed;
        const provided = std.fmt.parseInt(u64, nonce[8..text_length], 16) catch return .malformed;
        if (provided != self.mac(seconds)) return .malformed;

        const issued_ns = @as(i64, seconds) * std.time.ns_per_s;
        if (now_ns -| issued_ns > self.lifetime_ns) return .stale;
        // A timestamp far in the future means a clock jump or a forgery that
        // guessed the MAC; either way the nonce is not usable.
        if (issued_ns -| now_ns > std.time.ns_per_min) return .malformed;
        return .valid;
    }

    fn mac(self: *const NonceIssuer, seconds: u32) u64 {
        var message: [4]u8 = undefined;
        std.mem.writeInt(u32, &message, seconds, .big);
        var digest: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&digest, &message, &self.secret);
        return std.mem.readInt(u64, digest[0..8], .big);
    }

    fn secondsSince(now_ns: i64) u32 {
        if (now_ns <= 0) return 0;
        const seconds = @divTrunc(now_ns, std.time.ns_per_s);
        return @intCast(@min(seconds, std.math.maxInt(u32)));
    }
};

fn appendAuth(
    gpa: std.mem.Allocator,
    attributes: *std.ArrayList(stun.AttributeInput),
    auth: ?Auth,
) std.mem.Allocator.Error!void {
    const credentials = auth orelse return;
    try attributes.append(gpa, .{ .kind = stun.attribute_kind.username, .value = credentials.username });
    try attributes.append(gpa, .{ .kind = stun.attribute_kind.realm, .value = credentials.realm });
    try attributes.append(gpa, .{ .kind = stun.attribute_kind.nonce, .value = credentials.nonce });
}

fn buildMessage(
    gpa: std.mem.Allocator,
    method_value: u16,
    class: stun.Class,
    transaction_id: [12]u8,
    attributes: []const stun.AttributeInput,
    auth: ?Auth,
) Error![]u8 {
    return stun.buildWithOptions(gpa, method_value, class, transaction_id, attributes, .{
        .integrity_key = if (auth) |credentials| credentials.key[0..] else null,
        .fingerprint = true,
    });
}

// ---------------------------------------------------------------------------
// Requests and indications
// ---------------------------------------------------------------------------

pub fn buildAllocateRequest(gpa: std.mem.Allocator, transaction_id: [12]u8, auth: ?Auth) Error![]u8 {
    return buildAllocateRequestWith(gpa, transaction_id, auth, .{});
}

pub const AllocateRequestOptions = struct {
    transport_protocol: u8 = transport.udp,
    lifetime: ?u32 = null,
    /// `EVEN-PORT`: null omits the attribute, `false` asks for an even port,
    /// `true` also reserves the next port (R bit).
    even_port: ?bool = null,
    /// `RESERVATION-TOKEN`: use a port reserved by an earlier allocation.
    reservation_token: ?[8]u8 = null,
};

pub fn buildAllocateRequestWith(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    auth: ?Auth,
    options: AllocateRequestOptions,
) Error![]u8 {
    var transport_value = [_]u8{ options.transport_protocol, 0, 0, 0 };
    var lifetime_value: [4]u8 = undefined;
    var even_value: [1]u8 = undefined;

    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    try attributes.append(gpa, .{ .kind = attribute_kind.requested_transport, .value = &transport_value });
    if (options.lifetime) |lifetime| {
        std.mem.writeInt(u32, &lifetime_value, lifetime, .big);
        try attributes.append(gpa, .{ .kind = attribute_kind.lifetime, .value = &lifetime_value });
    }
    if (options.even_port) |reserve| {
        even_value[0] = if (reserve) even_port_reserve_flag else 0;
        try attributes.append(gpa, .{ .kind = attribute_kind.even_port, .value = &even_value });
    }
    if (options.reservation_token) |token| {
        try attributes.append(gpa, .{ .kind = attribute_kind.reservation_token, .value = &token });
    }

    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.allocate, .request, transaction_id, attributes.items, auth);
}

pub fn buildRefreshRequest(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    lifetime: u32,
    auth: ?Auth,
) Error![]u8 {
    var lifetime_value: [4]u8 = undefined;
    std.mem.writeInt(u32, &lifetime_value, lifetime, .big);

    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    try attributes.append(gpa, .{ .kind = attribute_kind.lifetime, .value = &lifetime_value });
    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.refresh, .request, transaction_id, attributes.items, auth);
}

pub fn buildCreatePermissionRequest(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    peers: []const stun.SocketAddress,
    auth: ?Auth,
) Error![]u8 {
    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    const values = try gpa.alloc([20]u8, peers.len);
    defer gpa.free(values);
    for (peers, 0..) |peer, index| {
        const value = stun.writeAddressValue(peer, transaction_id, true, &values[index]);
        try attributes.append(gpa, .{ .kind = attribute_kind.xor_peer_address, .value = value });
    }

    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.create_permission, .request, transaction_id, attributes.items, auth);
}

pub fn buildChannelBindRequest(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    channel: u16,
    peer: stun.SocketAddress,
    auth: ?Auth,
) Error![]u8 {
    if (channel < channel_number.min or channel > channel_number.max) return error.InvalidChannel;

    var channel_value: [4]u8 = .{ 0, 0, 0, 0 };
    std.mem.writeInt(u16, channel_value[0..2], channel, .big);
    var address_value: [20]u8 = undefined;
    const address = stun.writeAddressValue(peer, transaction_id, true, &address_value);

    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    try attributes.append(gpa, .{ .kind = attribute_kind.channel_number, .value = &channel_value });
    try attributes.append(gpa, .{ .kind = attribute_kind.xor_peer_address, .value = address });
    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.channel_bind, .request, transaction_id, attributes.items, auth);
}

pub fn buildSendIndication(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    peer: stun.SocketAddress,
    payload: []const u8,
    auth: ?Auth,
) Error![]u8 {
    var address_value: [20]u8 = undefined;
    const address = stun.writeAddressValue(peer, transaction_id, true, &address_value);

    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    try attributes.append(gpa, .{ .kind = attribute_kind.xor_peer_address, .value = address });
    try attributes.append(gpa, .{ .kind = attribute_kind.data, .value = payload });
    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.send, .indication, transaction_id, attributes.items, auth);
}

/// RFC 6062 section 4.3: ask the server to open a TCP connection to `peer`.
pub fn buildConnectRequest(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    peer: stun.SocketAddress,
    auth: ?Auth,
) Error![]u8 {
    var address_value: [20]u8 = undefined;
    const address = stun.writeAddressValue(peer, transaction_id, true, &address_value);

    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    try attributes.append(gpa, .{ .kind = attribute_kind.xor_peer_address, .value = address });
    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.connect, .request, transaction_id, attributes.items, auth);
}

/// RFC 6062 section 4.3: bind a fresh TCP connection to a pending peer data
/// connection identified by the value from the Connect success response.
pub fn buildConnectionBindRequest(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    connection_id: u32,
    auth: ?Auth,
) Error![]u8 {
    var value: [4]u8 = undefined;
    std.mem.writeInt(u32, &value, connection_id, .big);

    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    try attributes.append(gpa, .{ .kind = attribute_kind.connection_id, .value = &value });
    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.connection_bind, .request, transaction_id, attributes.items, auth);
}

/// RFC 6062 section 4.4: the server tells the client that a peer connected to
/// the relayed transport address.
pub fn buildConnectionAttempt(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    peer: stun.SocketAddress,
    connection_id: u32,
    auth: ?Auth,
) Error![]u8 {
    var address_value: [20]u8 = undefined;
    const address = stun.writeAddressValue(peer, transaction_id, true, &address_value);
    var id_value: [4]u8 = undefined;
    std.mem.writeInt(u32, &id_value, connection_id, .big);

    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    try attributes.append(gpa, .{ .kind = attribute_kind.xor_peer_address, .value = address });
    try attributes.append(gpa, .{ .kind = attribute_kind.connection_id, .value = &id_value });
    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.connection_attempt, .indication, transaction_id, attributes.items, auth);
}

pub fn buildDataIndication(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    peer: stun.SocketAddress,
    payload: []const u8,
    auth: ?Auth,
) Error![]u8 {
    var address_value: [20]u8 = undefined;
    const address = stun.writeAddressValue(peer, transaction_id, true, &address_value);

    var attributes: std.ArrayList(stun.AttributeInput) = .empty;
    defer attributes.deinit(gpa);

    try attributes.append(gpa, .{ .kind = attribute_kind.xor_peer_address, .value = address });
    try attributes.append(gpa, .{ .kind = attribute_kind.data, .value = payload });
    try appendAuth(gpa, &attributes, auth);
    return buildMessage(gpa, stun.method.data, .indication, transaction_id, attributes.items, auth);
}

// ---------------------------------------------------------------------------
// Responses
// ---------------------------------------------------------------------------

/// Builds a success response for any method. Used by the simulated server.
pub fn buildSuccessResponse(
    gpa: std.mem.Allocator,
    method_value: u16,
    transaction_id: [12]u8,
    attributes: []const stun.AttributeInput,
    auth: ?Auth,
) Error![]u8 {
    return buildMessage(gpa, method_value, .success_response, transaction_id, attributes, auth);
}

pub const Allocation = struct {
    relayed: stun.SocketAddress,
    lifetime: u32,
    transaction_id: [12]u8,
    /// Present when the Allocate request asked for EVEN-PORT with R=1.
    reservation_token: ?[8]u8 = null,
};

pub fn parseAllocateResponse(
    gpa: std.mem.Allocator,
    data: []const u8,
    key: []const u8,
) Error!Allocation {
    var message = try stun.parse(gpa, data);
    defer message.deinit(gpa);

    if (message.method != stun.method.allocate or message.class != .success_response) {
        return error.InvalidAttribute;
    }
    if (!stun.verifyIntegrity(data, key)) return error.IntegrityMismatch;

    const relayed_value = message.attribute(attribute_kind.xor_relayed_address) orelse return error.InvalidAttribute;
    const relayed = try stun.parseAddress(relayed_value, message.transaction_id, true);

    var lifetime_value = default_lifetime;
    if (message.attribute(attribute_kind.lifetime)) |value| {
        if (value.len == 4) lifetime_value = std.mem.readInt(u32, value[0..4], .big);
    }

    var reservation_token: ?[8]u8 = null;
    if (message.attribute(attribute_kind.reservation_token)) |value| {
        if (value.len != 8) return error.InvalidAttribute;
        reservation_token = value[0..8].*;
    }

    return .{
        .relayed = relayed,
        .lifetime = lifetime_value,
        .transaction_id = message.transaction_id,
        .reservation_token = reservation_token,
    };
}

/// RFC 6062: the Connect success response carries CONNECTION-ID (and echoes
/// XOR-PEER-ADDRESS).
pub const ConnectResult = struct {
    peer: ?stun.SocketAddress,
    connection_id: u32,
};

pub fn parseConnectResponse(
    gpa: std.mem.Allocator,
    data: []const u8,
    key: []const u8,
) Error!ConnectResult {
    var message = try stun.parse(gpa, data);
    defer message.deinit(gpa);

    if (message.method != stun.method.connect or message.class != .success_response) {
        return error.InvalidAttribute;
    }
    if (!stun.verifyIntegrity(data, key)) return error.IntegrityMismatch;

    const id_value = message.attribute(attribute_kind.connection_id) orelse return error.InvalidAttribute;
    if (id_value.len != 4) return error.InvalidAttribute;

    var peer: ?stun.SocketAddress = null;
    if (message.attribute(attribute_kind.xor_peer_address)) |value| {
        peer = try stun.parseAddress(value, message.transaction_id, true);
    }

    return .{
        .peer = peer,
        .connection_id = std.mem.readInt(u32, id_value[0..4], .big),
    };
}

pub const ConnectionAttemptEvent = struct {
    peer: stun.SocketAddress,
    connection_id: u32,
};

pub fn parseConnectionAttempt(
    gpa: std.mem.Allocator,
    data: []const u8,
    key: []const u8,
) Error!ConnectionAttemptEvent {
    var message = try stun.parse(gpa, data);
    defer message.deinit(gpa);

    if (message.method != stun.method.connection_attempt or message.class != .indication) {
        return error.InvalidAttribute;
    }
    if (!stun.verifyIntegrity(data, key)) return error.IntegrityMismatch;

    const peer_value = message.attribute(attribute_kind.xor_peer_address) orelse return error.InvalidAttribute;
    const id_value = message.attribute(attribute_kind.connection_id) orelse return error.InvalidAttribute;
    if (id_value.len != 4) return error.InvalidAttribute;

    return .{
        .peer = try stun.parseAddress(peer_value, message.transaction_id, true),
        .connection_id = std.mem.readInt(u32, id_value[0..4], .big),
    };
}

/// Verifies the class, method and MESSAGE-INTEGRITY of a plain success.
pub fn expectSuccess(
    gpa: std.mem.Allocator,
    data: []const u8,
    method_value: u16,
    key: []const u8,
) Error!void {
    var message = try stun.parse(gpa, data);
    defer message.deinit(gpa);

    if (message.method != method_value or message.class != .success_response) {
        return error.InvalidAttribute;
    }
    if (!stun.verifyIntegrity(data, key)) return error.IntegrityMismatch;
}

pub const ErrorCode = struct {
    code: u16,
    /// Borrowed from the message buffer.
    reason: []const u8,
};

pub fn parseErrorCode(gpa: std.mem.Allocator, data: []const u8) Error!ErrorCode {
    var message = try stun.parse(gpa, data);
    defer message.deinit(gpa);

    if (message.class != .error_response) return error.InvalidAttribute;
    const value = message.attribute(stun.attribute_kind.error_code) orelse return error.InvalidAttribute;
    if (value.len < 4) return error.InvalidAttribute;

    const class = value[2] & 0x07;
    const number = value[3];
    return .{
        .code = @as(u16, class) * 100 + number,
        .reason = value[4..],
    };
}

pub const DataIndication = struct {
    peer: stun.SocketAddress,
    payload: []const u8,
};

pub fn parseDataIndication(
    gpa: std.mem.Allocator,
    data: []const u8,
    key: []const u8,
) Error!DataIndication {
    var message = try stun.parse(gpa, data);
    defer message.deinit(gpa);

    if (message.method != stun.method.data or message.class != .indication) return error.InvalidAttribute;
    if (!stun.verifyIntegrity(data, key)) return error.IntegrityMismatch;

    const peer_value = message.attribute(attribute_kind.xor_peer_address) orelse return error.InvalidAttribute;
    const payload = message.attribute(attribute_kind.data) orelse return error.InvalidAttribute;
    return .{
        .peer = try stun.parseAddress(peer_value, message.transaction_id, true),
        .payload = payload,
    };
}

// ---------------------------------------------------------------------------
// ChannelData
// ---------------------------------------------------------------------------

/// ChannelData: channel number, payload length, payload, then zero padding to
/// a four-byte boundary. The length field excludes the padding.
pub fn buildChannelData(gpa: std.mem.Allocator, channel: u16, payload: []const u8) Error![]u8 {
    if (channel < channel_number.min or channel > channel_number.max) return error.InvalidChannel;
    if (payload.len > 0xFFFF) return error.TooLarge;

    const padded = (payload.len + 3) & ~@as(usize, 3);
    const message = try gpa.alloc(u8, 4 + padded);
    @memset(message, 0);
    std.mem.writeInt(u16, message[0..2], channel, .big);
    std.mem.writeInt(u16, message[2..4], @intCast(payload.len), .big);
    @memcpy(message[4..][0..payload.len], payload);
    return message;
}

pub const ChannelPayload = struct {
    channel: u16,
    payload: []const u8,
};

pub fn parseChannelData(data: []const u8) ?ChannelPayload {
    if (data.len < 4) return null;
    const channel = std.mem.readInt(u16, data[0..2], .big);
    if (channel < channel_number.min or channel > channel_number.max) return null;
    const length = std.mem.readInt(u16, data[2..4], .big);
    if (4 + @as(usize, length) > data.len) return null;
    return .{ .channel = channel, .payload = data[4..][0..length] };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn ipv4(bytes: [4]u8, port: u16) stun.SocketAddress {
    var address: [16]u8 = @splat(0);
    @memcpy(address[0..4], &bytes);
    return .{ .family = .ipv4, .port = port, .address = address };
}

const test_transaction = [12]u8{ 0xaa, 0xbb, 0xcc, 0xdd, 0, 1, 2, 3, 4, 5, 6, 7 };

test "allocate request carries credentials and integrity" {
    const gpa = std.testing.allocator;
    const auth = authForKey("alice", "example.org", "nonce-1", "secret");

    const request = try buildAllocateRequest(gpa, test_transaction, auth);
    defer gpa.free(request);

    try std.testing.expect(stun.verifyIntegrity(request, &auth.key));
    try std.testing.expect(stun.verifyFingerprint(request));

    var message = try stun.parse(gpa, request);
    defer message.deinit(gpa);
    try std.testing.expectEqual(stun.method.allocate, message.method);
    try std.testing.expectEqual(stun.Class.request, message.class);
    try std.testing.expectEqualSlices(u8, "alice", message.attribute(stun.attribute_kind.username).?);
    try std.testing.expectEqualSlices(u8, "example.org", message.attribute(stun.attribute_kind.realm).?);

    const requested = message.attribute(attribute_kind.requested_transport).?;
    try std.testing.expectEqual(@as(u8, transport.udp), requested[0]);
}

test "allocate response decodes relayed address and lifetime" {
    const gpa = std.testing.allocator;
    const auth = authForKey("alice", "example.org", "nonce-1", "secret");
    const relayed = ipv4(.{ 198, 51, 100, 9 }, 49152);

    var address_value: [20]u8 = undefined;
    const address = stun.writeAddressValue(relayed, test_transaction, true, &address_value);
    var lifetime_value: [4]u8 = undefined;
    std.mem.writeInt(u32, &lifetime_value, 600, .big);

    const attributes = [_]stun.AttributeInput{
        .{ .kind = attribute_kind.xor_relayed_address, .value = address },
        .{ .kind = attribute_kind.lifetime, .value = &lifetime_value },
    };
    const response = try buildSuccessResponse(gpa, stun.method.allocate, test_transaction, &attributes, auth);
    defer gpa.free(response);

    const allocation = try parseAllocateResponse(gpa, response, &auth.key);
    try std.testing.expectEqual(relayed, allocation.relayed);
    try std.testing.expectEqual(@as(u32, 600), allocation.lifetime);
    try std.testing.expectEqualSlices(u8, &test_transaction, &allocation.transaction_id);

    try std.testing.expectError(error.IntegrityMismatch, parseAllocateResponse(gpa, response, "wrong"));
}

test "create permission repeats XOR-PEER-ADDRESS" {
    const gpa = std.testing.allocator;
    const auth = authForKey("alice", "example.org", "nonce-1", "secret");
    const peers = [_]stun.SocketAddress{
        ipv4(.{ 203, 0, 113, 7 }, 3478),
        ipv4(.{ 203, 0, 113, 8 }, 3479),
    };

    const request = try buildCreatePermissionRequest(gpa, test_transaction, &peers, auth);
    defer gpa.free(request);

    var message = try stun.parse(gpa, request);
    defer message.deinit(gpa);
    try std.testing.expectEqual(stun.method.create_permission, message.method);

    var count: usize = 0;
    for (message.attributes) |attribute| {
        if (attribute.kind == attribute_kind.xor_peer_address) {
            const peer = try stun.parseAddress(attribute.value, message.transaction_id, true);
            try std.testing.expectEqual(peers[count], peer);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "channel bind layout matches RFC 5766" {
    const gpa = std.testing.allocator;
    const auth = authForKey("alice", "example.org", "nonce-1", "secret");
    const peer = ipv4(.{ 203, 0, 113, 7 }, 3478);

    const request = try buildChannelBindRequest(gpa, test_transaction, 0x4001, peer, auth);
    defer gpa.free(request);

    var message = try stun.parse(gpa, request);
    defer message.deinit(gpa);

    const channel_value = message.attribute(attribute_kind.channel_number).?;
    try std.testing.expectEqual(@as(usize, 4), channel_value.len);
    try std.testing.expectEqual(@as(u16, 0x4001), std.mem.readInt(u16, channel_value[0..2], .big));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, channel_value[2..4], .big));

    const peer_value = message.attribute(attribute_kind.xor_peer_address).?;
    try std.testing.expectEqual(peer, try stun.parseAddress(peer_value, message.transaction_id, true));

    const max_channel = try buildChannelBindRequest(gpa, test_transaction, channel_number.max, peer, auth);
    defer gpa.free(max_channel);
    try std.testing.expectError(
        error.InvalidChannel,
        buildChannelBindRequest(gpa, test_transaction, channel_number.max + 1, peer, auth),
    );
}

test "channel data pads to four bytes and excludes padding from the length" {
    const gpa = std.testing.allocator;
    const message = try buildChannelData(gpa, 0x4001, "hello");
    defer gpa.free(message);

    try std.testing.expectEqual(@as(usize, 12), message.len);
    try std.testing.expectEqual(@as(u16, 0x4001), std.mem.readInt(u16, message[0..2], .big));
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, message[2..4], .big));
    try std.testing.expectEqualStrings("hello", message[4..9]);
    try std.testing.expectEqual(@as(u8, 0), message[9]);

    const parsed = parseChannelData(message).?;
    try std.testing.expectEqual(@as(u16, 0x4001), parsed.channel);
    try std.testing.expectEqualStrings("hello", parsed.payload);

    try std.testing.expectError(error.InvalidChannel, buildChannelData(gpa, 0x3FFF, "x"));
    const max_message = try buildChannelData(gpa, channel_number.max, "x");
    defer gpa.free(max_message);
    const max_parsed = parseChannelData(max_message).?;
    try std.testing.expectEqual(@as(u16, 0x4FFF), max_parsed.channel);
    try std.testing.expectEqualStrings("x", max_parsed.payload);
    try std.testing.expectError(error.InvalidChannel, buildChannelData(gpa, 0x5000, "x"));

    const reserved = [_]u8{ 0x50, 0x00, 0x00, 0x01, 'x', 0, 0, 0 };
    try std.testing.expect(parseChannelData(&reserved) == null);

    var prefix: usize = 0;
    while (prefix < message.len) : (prefix += 1) {
        _ = parseChannelData(message[0..prefix]);
    }

    var mutated: [12]u8 = message[0..12].*;
    try std.testing.expect(parseChannelData(&mutated) != null);
    mutated[3] ^= 0xff;
    try std.testing.expect(parseChannelData(&mutated) == null);
}

test "send indication round trips as a data indication" {
    const gpa = std.testing.allocator;
    const auth = authForKey("alice", "example.org", "nonce-1", "secret");
    const peer = ipv4(.{ 203, 0, 113, 7 }, 3478);

    const indication = try buildSendIndication(gpa, test_transaction, peer, "payload", auth);
    defer gpa.free(indication);

    var message = try stun.parse(gpa, indication);
    defer message.deinit(gpa);
    try std.testing.expectEqual(stun.method.send, message.method);
    try std.testing.expectEqual(stun.Class.indication, message.class);

    const inbound = try buildDataIndication(gpa, test_transaction, peer, "reply", auth);
    defer gpa.free(inbound);

    const data = try parseDataIndication(gpa, inbound, &auth.key);
    try std.testing.expectEqual(peer, data.peer);
    try std.testing.expectEqualStrings("reply", data.payload);
    try std.testing.expectError(error.IntegrityMismatch, parseDataIndication(gpa, inbound, "nope"));
}

test "error responses expose the numeric code" {
    const gpa = std.testing.allocator;
    const value = [_]u8{ 0, 0, 4, 37, 'S', 't', 'a', 'l', 'e', ' ', 'N', 'o', 'n', 'c', 'e' };
    const attributes = [_]stun.AttributeInput{
        .{ .kind = stun.attribute_kind.error_code, .value = &value },
    };
    const response = try buildMessage(gpa, stun.method.allocate, .error_response, test_transaction, &attributes, null);
    defer gpa.free(response);

    const parsed = try parseErrorCode(gpa, response);
    try std.testing.expectEqual(@as(u16, 437), parsed.code);
    try std.testing.expectEqualStrings("Stale Nonce", parsed.reason);
}
