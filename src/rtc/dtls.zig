//! Minimal DTLS 1.2 wire format and key schedule (RFC 6347).
//!
//! Implemented:
//!   - record layer: 13-byte header, epoch, 48-bit sequence number
//!   - handshake framing: 12-byte header, message_seq, fragment offset
//!   - ClientHello / HelloVerifyRequest / ServerHello
//!   - extensions: supported_groups, ec_point_formats, use_srtp
//!   - X25519 ECDHE, TLS 1.2 P_SHA256 PRF, master secret, key block
//!   - AES-128-GCM record protection with the RFC 5288 nonce and AAD
//!   - Finished verify_data over the DTLS transcript
//!   - handshake fragmentation, reassembly and a retransmission timer
//!
//! Implemented later in this module: X.509 certificate messages, ECDSA
//! ServerKeyExchange, CertificateVerify, chain/CRL validation, and SRTP key
//! export. This remains a lesson-focused DTLS 1.2 subset, not a production TLS
//! stack; callers must use the validated certificate-chain path before treating
//! a peer as authenticated.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const X25519 = std.crypto.dh.X25519;

pub const content_type = struct {
    pub const change_cipher_spec: u8 = 20;
    pub const alert: u8 = 21;
    pub const handshake: u8 = 22;
    pub const application_data: u8 = 23;
};

pub const protocol_version = struct {
    pub const dtls1_0: u16 = 0xFEFF;
    pub const dtls1_2: u16 = 0xFEFD;
};

pub const handshake_type = struct {
    pub const hello_request: u8 = 0;
    pub const client_hello: u8 = 1;
    pub const server_hello: u8 = 2;
    pub const hello_verify_request: u8 = 3;
    pub const certificate: u8 = 11;
    pub const server_key_exchange: u8 = 12;
    pub const server_hello_done: u8 = 14;
    pub const client_key_exchange: u8 = 16;
    pub const finished: u8 = 20;
};

pub const cipher_suite = struct {
    pub const ecdhe_ecdsa_aes_128_gcm_sha256: u16 = 0xC02B;
    pub const ecdhe_rsa_aes_128_gcm_sha256: u16 = 0xC02F;
    pub const ecdhe_ecdsa_chacha20_poly1305_sha256: u16 = 0xCCA9;
};

pub const extension_type = struct {
    pub const supported_groups: u16 = 10;
    pub const ec_point_formats: u16 = 11;
    pub const use_srtp: u16 = 14;
};

pub const named_group = struct {
    pub const x25519: u16 = 29;
    pub const secp256r1: u16 = 23;
};

pub const record_header_length: usize = 13;
pub const handshake_header_length: usize = 12;
pub const explicit_nonce_length: usize = 8;
pub const aead_key_length: usize = 16;
pub const aead_iv_length: usize = 4;
pub const aead_tag_length: usize = 16;
pub const master_secret_length: usize = 48;
pub const finished_length: usize = 12;

pub const Error = error{
    Truncated,
    InvalidVersion,
    InvalidLength,
    InvalidMessage,
    AuthenticationFailed,
    TooLarge,
    /// The reassembler already buffers the maximum number of incomplete
    /// handshake messages.
    ReassemblyFull,
} || std.mem.Allocator.Error;

// ---------------------------------------------------------------------------
// Record layer
// ---------------------------------------------------------------------------

pub const Record = struct {
    content_type: u8,
    version: u16,
    epoch: u16,
    sequence: u48,
    /// Record payload, still encrypted when the record is protected.
    fragment: []const u8,
};

/// Splits a datagram into records. DTLS records never span datagrams, so a
/// short final record is an error rather than something to wait for.
pub fn parseRecords(gpa: std.mem.Allocator, data: []const u8) Error![]Record {
    var list: std.ArrayList(Record) = .empty;
    errdefer list.deinit(gpa);

    var offset: usize = 0;
    while (offset < data.len) {
        if (offset + record_header_length > data.len) return error.Truncated;
        const version_value = readU16(data[offset + 1 ..][0..2]);
        if (version_value != protocol_version.dtls1_2 and version_value != protocol_version.dtls1_0) {
            return error.InvalidVersion;
        }

        const epoch = readU16(data[offset + 3 ..][0..2]);
        const sequence = readU48(data[offset + 5 ..][0..6]);
        const length = readU16(data[offset + 11 ..][0..2]);
        const body_start = offset + record_header_length;
        if (body_start + length > data.len) return error.Truncated;

        try list.append(gpa, .{
            .content_type = data[offset],
            .version = version_value,
            .epoch = epoch,
            .sequence = sequence,
            .fragment = data[body_start..][0..length],
        });
        offset = body_start + length;
    }

    return list.toOwnedSlice(gpa);
}

pub fn buildRecord(
    gpa: std.mem.Allocator,
    content: u8,
    epoch: u16,
    sequence: u48,
    version_value: u16,
    fragment: []const u8,
) Error![]u8 {
    if (fragment.len > 0xFFFF) return error.TooLarge;

    const message = try gpa.alloc(u8, record_header_length + fragment.len);
    message[0] = content;
    writeU16(message[1..3], version_value);
    writeU16(message[3..5], epoch);
    writeU48(message[5..11], sequence);
    writeU16(message[11..13], @intCast(fragment.len));
    @memcpy(message[record_header_length..], fragment);
    return message;
}

// ---------------------------------------------------------------------------
// Handshake framing
// ---------------------------------------------------------------------------

pub const Message = struct {
    msg_type: u8,
    message_seq: u16,
    fragment_offset: u24,
    fragment_length: u24,
    /// Total body length declared by the message.
    body_length: u24,
    /// Bytes carried by this message; the whole body when unfragmented.
    body: []const u8,
};

/// Parses one handshake message. Fragments are accepted and reported, but the
/// caller is responsible for reassembly.
pub fn parseHandshake(data: []const u8) Error!Message {
    if (data.len < handshake_header_length) return error.Truncated;

    const body_length: u24 = readU24(data[1..4]);
    const message_seq = readU16(data[4..6]);
    const fragment_offset: u24 = readU24(data[6..9]);
    const fragment_length: u24 = readU24(data[9..12]);

    if (fragment_length > data.len - handshake_header_length) return error.Truncated;
    if (@as(u32, fragment_offset) + @as(u32, fragment_length) > @as(u32, body_length)) {
        return error.InvalidLength;
    }

    return .{
        .msg_type = data[0],
        .message_seq = message_seq,
        .fragment_offset = fragment_offset,
        .fragment_length = fragment_length,
        .body_length = body_length,
        .body = data[handshake_header_length..][0..fragment_length],
    };
}

/// Builds one unfragmented handshake message.
pub fn buildHandshake(
    gpa: std.mem.Allocator,
    msg_type_value: u8,
    message_seq: u16,
    body: []const u8,
) Error![]u8 {
    return buildHandshakeFragment(gpa, msg_type_value, message_seq, body.len, 0, body);
}

/// Builds one fragment of a handshake message. `total_length` is the length of
/// the whole body; `offset` and `fragment` describe the slice this message
/// carries. A complete message is offset 0 with `fragment.len == total_length`.
pub fn buildHandshakeFragment(
    gpa: std.mem.Allocator,
    msg_type_value: u8,
    message_seq: u16,
    total_length: usize,
    offset: usize,
    fragment: []const u8,
) Error![]u8 {
    if (total_length > 0xFF_FFFF or offset > total_length) return error.TooLarge;
    if (fragment.len > total_length - offset) return error.InvalidLength;

    const message = try gpa.alloc(u8, handshake_header_length + fragment.len);
    message[0] = msg_type_value;
    writeU24(message[1..4], @intCast(total_length));
    writeU16(message[4..6], message_seq);
    writeU24(message[6..9], @intCast(offset));
    writeU24(message[9..12], @intCast(fragment.len));
    @memcpy(message[handshake_header_length..], fragment);
    return message;
}

/// Splits one handshake body into fragments of at most `max_fragment` bytes.
/// An empty body still produces one zero-length fragment. Free the result with
/// `deinitFragments`.
pub fn buildHandshakeFragments(
    gpa: std.mem.Allocator,
    msg_type_value: u8,
    message_seq: u16,
    body: []const u8,
    max_fragment: usize,
) Error![]const []u8 {
    if (max_fragment == 0 or max_fragment > 0xFF_FFFF) return error.InvalidLength;

    const count = if (body.len == 0) 1 else (body.len + max_fragment - 1) / max_fragment;
    const list = try gpa.alloc([]u8, count);
    var built: usize = 0;
    errdefer {
        for (list[0..built]) |fragment| gpa.free(fragment);
        gpa.free(list);
    }

    for (list, 0..) |*slot, index| {
        const offset = index * max_fragment;
        const take = @min(max_fragment, body.len - offset);
        slot.* = try buildHandshakeFragment(
            gpa,
            msg_type_value,
            message_seq,
            body.len,
            offset,
            body[offset..][0..take],
        );
        built += 1;
    }

    return list;
}

pub fn deinitFragments(gpa: std.mem.Allocator, fragments: []const []u8) void {
    for (fragments) |fragment| gpa.free(fragment);
    gpa.free(fragments);
}

/// Reassembles fragmented handshake messages.
///
/// Fragments may arrive out of order, overlap, or be duplicated. Completed
/// messages are returned in `message_seq` order: a message that completes
/// before its predecessor is held back until the gap is filled. The first
/// message to complete establishes the starting sequence number, so a receiver
/// that joins an established handshake still makes progress.
///
/// Returned messages include the 12-byte handshake header and are owned by the
/// caller.
pub const HandshakeReassembler = struct {
    gpa: std.mem.Allocator,
    max_message_bytes: usize = 64 * 1024,
    max_pending: usize = 8,
    pending: std.ArrayList(Partial) = .empty,
    ready: std.ArrayList(Ready) = .empty,
    next_sequence: ?u16 = null,

    const Partial = struct {
        msg_type: u8,
        message_seq: u16,
        total: usize,
        filled: usize,
        body: []u8,
        covered: []u8,

        fn copy(self: *Partial, offset: usize, bytes: []const u8) void {
            for (bytes, 0..) |byte, index| {
                const at = offset + index;
                if (self.covered[at] == 0) {
                    self.covered[at] = 1;
                    self.filled += 1;
                }
                self.body[at] = byte;
            }
        }
    };

    const Ready = struct {
        sequence: u16,
        bytes: []u8,
    };

    pub fn init(gpa: std.mem.Allocator, max_message_bytes: usize) HandshakeReassembler {
        return .{ .gpa = gpa, .max_message_bytes = max_message_bytes };
    }

    pub fn deinit(self: *HandshakeReassembler) void {
        for (self.pending.items) |partial| {
            self.gpa.free(partial.body);
            self.gpa.free(partial.covered);
        }
        self.pending.deinit(self.gpa);
        for (self.ready.items) |entry| self.gpa.free(entry.bytes);
        self.ready.deinit(self.gpa);
        self.* = undefined;
    }

    /// Adds one fragment. Inconsistent parameters for an already buffered
    /// `message_seq` are rejected rather than mixed together.
    pub fn add(self: *HandshakeReassembler, message: Message) Error!void {
        const total = @as(usize, message.body_length);
        if (total > self.max_message_bytes) return error.TooLarge;

        if (self.next_sequence) |expected| {
            if (message.message_seq < expected) return; // already delivered
        }

        const offset = @as(usize, message.fragment_offset);
        if (offset + message.body.len > total) return error.InvalidLength;

        for (self.pending.items, 0..) |*partial, index| {
            if (partial.message_seq != message.message_seq) continue;
            if (partial.msg_type != message.msg_type or partial.total != total) {
                return error.InvalidMessage;
            }
            partial.copy(offset, message.body);
            if (partial.filled == partial.total) try self.complete(index);
            return;
        }

        if (self.pending.items.len >= self.max_pending) return error.ReassemblyFull;

        const body = try self.gpa.alloc(u8, total);
        errdefer self.gpa.free(body);
        const covered = try self.gpa.alloc(u8, total);
        errdefer self.gpa.free(covered);
        @memset(body, 0);
        @memset(covered, 0);

        try self.pending.append(self.gpa, .{
            .msg_type = message.msg_type,
            .message_seq = message.message_seq,
            .total = total,
            .filled = 0,
            .body = body,
            .covered = covered,
        });

        const index = self.pending.items.len - 1;
        const partial = &self.pending.items[index];
        partial.copy(offset, message.body);
        if (partial.filled == partial.total) try self.complete(index);
    }

    /// Returns the next complete message in sequence order, or null while a gap
    /// remains.
    pub fn next(self: *HandshakeReassembler) ?[]u8 {
        if (self.next_sequence) |expected| {
            var index: usize = 0;
            while (index < self.ready.items.len) {
                if (self.ready.items[index].sequence < expected) {
                    const stale = self.ready.orderedRemove(index);
                    self.gpa.free(stale.bytes);
                } else {
                    index += 1;
                }
            }
        }

        var best: ?usize = null;
        if (self.next_sequence) |expected| {
            for (self.ready.items, 0..) |entry, index| {
                if (entry.sequence == expected) {
                    best = index;
                    break;
                }
            }
        } else if (self.ready.items.len != 0) {
            best = 0;
            for (self.ready.items, 0..) |entry, index| {
                if (entry.sequence < self.ready.items[best.?].sequence) best = index;
            }
        }

        const index = best orelse return null;
        const entry = self.ready.orderedRemove(index);
        self.next_sequence = entry.sequence +% 1;
        return entry.bytes;
    }

    fn complete(self: *HandshakeReassembler, index: usize) Error!void {
        const partial = self.pending.orderedRemove(index);
        const message = try self.gpa.alloc(u8, handshake_header_length + partial.total);
        message[0] = partial.msg_type;
        writeU24(message[1..4], @intCast(partial.total));
        writeU16(message[4..6], partial.message_seq);
        writeU24(message[6..9], 0);
        writeU24(message[9..12], @intCast(partial.total));
        @memcpy(message[handshake_header_length..], partial.body);

        self.gpa.free(partial.body);
        self.gpa.free(partial.covered);

        self.ready.append(self.gpa, .{ .sequence = partial.message_seq, .bytes = message }) catch |err| {
            self.gpa.free(message);
            return err;
        };
    }
};

/// Retransmission timer for one DTLS flight.
///
/// Time is caller-supplied so lessons can use virtual milliseconds and tests
/// stay deterministic. The timeout starts at 1 s and doubles up to 60 s; after
/// `max_retries` retransmissions the handshake is considered failed.
pub const Flight = struct {
    retries: u8 = 0,
    max_retries: u8 = 6,
    initial_timeout_ms: u32 = 1000,
    max_timeout_ms: u32 = 60_000,
    timeout_ms: u32 = 1000,
    deadline_ms: u64 = 0,
    armed: bool = false,

    pub fn arm(self: *Flight, now_ms: u64) void {
        self.armed = true;
        self.retries = 0;
        self.timeout_ms = self.initial_timeout_ms;
        self.deadline_ms = now_ms + self.timeout_ms;
    }

    pub fn expired(self: *const Flight, now_ms: u64) bool {
        return self.armed and now_ms >= self.deadline_ms;
    }

    /// Records one retransmission and doubles the timeout. Returns false when
    /// the timer is disarmed or the retry budget is spent.
    pub fn noteRetransmit(self: *Flight, now_ms: u64) bool {
        if (!self.armed or self.retries >= self.max_retries) return false;
        self.retries += 1;
        const doubled = @min(@as(u64, self.timeout_ms) * 2, self.max_timeout_ms);
        self.timeout_ms = @intCast(doubled);
        self.deadline_ms = now_ms + self.timeout_ms;
        return true;
    }

    pub fn reset(self: *Flight) void {
        self.armed = false;
        self.retries = 0;
        self.timeout_ms = self.initial_timeout_ms;
        self.deadline_ms = 0;
    }
};

// ---------------------------------------------------------------------------
// Handshake bodies
// ---------------------------------------------------------------------------

pub const ClientHelloInput = struct {
    version: u16 = protocol_version.dtls1_2,
    random: [32]u8,
    session_id: []const u8 = &.{},
    cookie: []const u8 = &.{},
    cipher_suites: []const u16,
    compression_methods: []const u8 = &[_]u8{0},
    /// Raw extension block, without the leading two-byte total length.
    extensions: []const u8 = &.{},
};

pub fn buildClientHello(gpa: std.mem.Allocator, input: ClientHelloInput) Error![]u8 {
    if (input.session_id.len > 255 or input.cookie.len > 255 or input.compression_methods.len > 255) {
        return error.TooLarge;
    }
    if (input.cipher_suites.len > 0x7FFF) return error.TooLarge;
    if (input.extensions.len > 0xFFFF) return error.TooLarge;

    const extension_field: usize = if (input.extensions.len == 0) 0 else 2 + input.extensions.len;
    const length = 2 + 32 + 1 + input.session_id.len + 1 + input.cookie.len +
        2 + input.cipher_suites.len * 2 + 1 + input.compression_methods.len + extension_field;

    const body = try gpa.alloc(u8, length);
    errdefer gpa.free(body);

    var offset: usize = 0;
    writeU16(body[offset..][0..2], input.version);
    offset += 2;
    @memcpy(body[offset..][0..32], &input.random);
    offset += 32;

    body[offset] = @intCast(input.session_id.len);
    offset += 1;
    @memcpy(body[offset..][0..input.session_id.len], input.session_id);
    offset += input.session_id.len;

    body[offset] = @intCast(input.cookie.len);
    offset += 1;
    @memcpy(body[offset..][0..input.cookie.len], input.cookie);
    offset += input.cookie.len;

    writeU16(body[offset..][0..2], @intCast(input.cipher_suites.len * 2));
    offset += 2;
    for (input.cipher_suites) |suite| {
        writeU16(body[offset..][0..2], suite);
        offset += 2;
    }

    body[offset] = @intCast(input.compression_methods.len);
    offset += 1;
    @memcpy(body[offset..][0..input.compression_methods.len], input.compression_methods);
    offset += input.compression_methods.len;

    if (input.extensions.len != 0) {
        writeU16(body[offset..][0..2], @intCast(input.extensions.len));
        offset += 2;
        @memcpy(body[offset..][0..input.extensions.len], input.extensions);
        offset += input.extensions.len;
    }

    if (offset != body.len) return error.InvalidLength;
    return body;
}

pub const ClientHello = struct {
    version: u16,
    random: [32]u8,
    session_id: []u8,
    cookie: []u8,
    cipher_suites: []u16,
    compression_methods: []u8,
    extensions: []u8,

    pub fn deinit(self: *ClientHello, gpa: std.mem.Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.cookie);
        gpa.free(self.cipher_suites);
        gpa.free(self.compression_methods);
        gpa.free(self.extensions);
        self.* = undefined;
    }
};

pub fn parseClientHello(gpa: std.mem.Allocator, body: []const u8) Error!ClientHello {
    if (body.len < 2 + 32) return error.Truncated;

    var offset: usize = 0;
    const version_value = readU16(body[offset..][0..2]);
    offset += 2;

    var random: [32]u8 = undefined;
    @memcpy(&random, body[offset..][0..32]);
    offset += 32;

    if (offset + 1 > body.len) return error.Truncated;
    const session_length = body[offset];
    offset += 1;
    if (offset + session_length > body.len) return error.Truncated;
    const session_id = try gpa.dupe(u8, body[offset..][0..session_length]);
    errdefer gpa.free(session_id);
    offset += session_length;

    if (offset + 1 > body.len) return error.Truncated;
    const cookie_length = body[offset];
    offset += 1;
    if (offset + cookie_length > body.len) return error.Truncated;
    const cookie = try gpa.dupe(u8, body[offset..][0..cookie_length]);
    errdefer gpa.free(cookie);
    offset += cookie_length;

    if (offset + 2 > body.len) return error.Truncated;
    const suites_length = readU16(body[offset..][0..2]);
    offset += 2;
    if (suites_length % 2 != 0) return error.InvalidLength;
    if (offset + suites_length > body.len) return error.Truncated;
    const suite_count = suites_length / 2;
    const suites = try gpa.alloc(u16, suite_count);
    errdefer gpa.free(suites);
    for (suites, 0..) |*suite, index| {
        suite.* = readU16(body[offset + index * 2 ..][0..2]);
    }
    offset += suites_length;

    if (offset + 1 > body.len) return error.Truncated;
    const compression_length = body[offset];
    offset += 1;
    if (offset + compression_length > body.len) return error.Truncated;
    const compression = try gpa.dupe(u8, body[offset..][0..compression_length]);
    errdefer gpa.free(compression);
    offset += compression_length;

    var extensions: []u8 = try gpa.alloc(u8, 0);
    errdefer gpa.free(extensions);
    if (offset < body.len) {
        if (offset + 2 > body.len) return error.Truncated;
        const extension_length = readU16(body[offset..][0..2]);
        offset += 2;
        if (offset + extension_length != body.len) return error.InvalidLength;
        const replacement = try gpa.dupe(u8, body[offset..][0..extension_length]);
        gpa.free(extensions);
        extensions = replacement;
        offset += extension_length;
    }
    if (offset != body.len) return error.InvalidLength;

    return .{
        .version = version_value,
        .random = random,
        .session_id = session_id,
        .cookie = cookie,
        .cipher_suites = suites,
        .compression_methods = compression,
        .extensions = extensions,
    };
}

pub const ServerHelloInput = struct {
    version: u16 = protocol_version.dtls1_2,
    random: [32]u8,
    session_id: []const u8 = &.{},
    cipher_suite: u16,
    compression_method: u8 = 0,
    extensions: []const u8 = &.{},
};

pub fn buildServerHello(gpa: std.mem.Allocator, input: ServerHelloInput) Error![]u8 {
    if (input.session_id.len > 255) return error.TooLarge;
    if (input.extensions.len > 0xFFFF) return error.TooLarge;

    const extension_field: usize = if (input.extensions.len == 0) 0 else 2 + input.extensions.len;
    const length = 2 + 32 + 1 + input.session_id.len + 2 + 1 + extension_field;

    const body = try gpa.alloc(u8, length);
    errdefer gpa.free(body);

    var offset: usize = 0;
    writeU16(body[offset..][0..2], input.version);
    offset += 2;
    @memcpy(body[offset..][0..32], &input.random);
    offset += 32;

    body[offset] = @intCast(input.session_id.len);
    offset += 1;
    @memcpy(body[offset..][0..input.session_id.len], input.session_id);
    offset += input.session_id.len;

    writeU16(body[offset..][0..2], input.cipher_suite);
    offset += 2;
    body[offset] = input.compression_method;
    offset += 1;

    if (input.extensions.len != 0) {
        writeU16(body[offset..][0..2], @intCast(input.extensions.len));
        offset += 2;
        @memcpy(body[offset..][0..input.extensions.len], input.extensions);
        offset += input.extensions.len;
    }

    if (offset != body.len) return error.InvalidLength;
    return body;
}

pub const ServerHello = struct {
    version: u16,
    random: [32]u8,
    session_id: []u8,
    cipher_suite: u16,
    compression_method: u8,
    extensions: []u8,

    pub fn deinit(self: *ServerHello, gpa: std.mem.Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.extensions);
        self.* = undefined;
    }
};

pub fn parseServerHello(gpa: std.mem.Allocator, body: []const u8) Error!ServerHello {
    if (body.len < 2 + 32 + 1) return error.Truncated;

    var offset: usize = 0;
    const version_value = readU16(body[offset..][0..2]);
    offset += 2;

    var random: [32]u8 = undefined;
    @memcpy(&random, body[offset..][0..32]);
    offset += 32;

    const session_length = body[offset];
    offset += 1;
    if (offset + session_length + 3 > body.len) return error.Truncated;
    const session_id = try gpa.dupe(u8, body[offset..][0..session_length]);
    errdefer gpa.free(session_id);
    offset += session_length;

    const suite = readU16(body[offset..][0..2]);
    offset += 2;
    const compression = body[offset];
    offset += 1;

    var extensions: []u8 = try gpa.alloc(u8, 0);
    errdefer gpa.free(extensions);
    if (offset < body.len) {
        if (offset + 2 > body.len) return error.Truncated;
        const extension_length = readU16(body[offset..][0..2]);
        offset += 2;
        if (offset + extension_length != body.len) return error.InvalidLength;
        const replacement = try gpa.dupe(u8, body[offset..][0..extension_length]);
        gpa.free(extensions);
        extensions = replacement;
        offset += extension_length;
    }
    if (offset != body.len) return error.InvalidLength;

    return .{
        .version = version_value,
        .random = random,
        .session_id = session_id,
        .cipher_suite = suite,
        .compression_method = compression,
        .extensions = extensions,
    };
}

pub fn buildHelloVerifyRequest(gpa: std.mem.Allocator, version_value: u16, cookie: []const u8) Error![]u8 {
    if (cookie.len > 255) return error.TooLarge;

    const body = try gpa.alloc(u8, 2 + 1 + cookie.len);
    writeU16(body[0..2], version_value);
    body[2] = @intCast(cookie.len);
    @memcpy(body[3..], cookie);
    return body;
}

pub const HelloVerifyRequest = struct {
    version: u16,
    cookie: []u8,

    pub fn deinit(self: *HelloVerifyRequest, gpa: std.mem.Allocator) void {
        gpa.free(self.cookie);
        self.* = undefined;
    }
};

pub fn parseHelloVerifyRequest(gpa: std.mem.Allocator, body: []const u8) Error!HelloVerifyRequest {
    if (body.len < 3) return error.Truncated;
    const cookie_length = body[2];
    if (3 + cookie_length != body.len) return error.InvalidLength;
    return .{
        .version = readU16(body[0..2]),
        .cookie = try gpa.dupe(u8, body[3..][0..cookie_length]),
    };
}

// ---------------------------------------------------------------------------
// ServerKeyExchange and its ECDSA signature (TLS 1.2, RFC 4492)
// ---------------------------------------------------------------------------

pub const curve_type = struct {
    pub const named_curve: u8 = 3;
};

pub const signature_scheme = struct {
    pub const hash_sha256: u8 = 4;
    pub const ecdsa: u8 = 3;
};

pub const EcdsaKeyPair = std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair;
pub const EcdsaPublicKey = std.crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey;
pub const EcdsaSignature = std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature;

pub const ServerKeyExchange = struct {
    curve_type: u8,
    named_curve: u16,
    public_key: []u8,
    hash_algorithm: u8,
    signature_algorithm: u8,
    signature: []u8,
    /// Exact bytes covered by the signature (curve type through public key).
    params: []u8,

    pub fn deinit(self: *ServerKeyExchange, gpa: std.mem.Allocator) void {
        gpa.free(self.public_key);
        gpa.free(self.signature);
        gpa.free(self.params);
        self.* = undefined;
    }
};

/// Builds the parameter block: curve_type, named_curve, public key length and
/// the ECDHE public key. This is the part the signature covers.
pub fn buildServerKeyExchangeParams(
    gpa: std.mem.Allocator,
    curve_type_value: u8,
    named_curve_value: u16,
    public_key: []const u8,
) Error![]u8 {
    if (public_key.len > 255) return error.TooLarge;

    const params = try gpa.alloc(u8, 4 + public_key.len);
    params[0] = curve_type_value;
    writeU16(params[1..3], named_curve_value);
    params[3] = @intCast(public_key.len);
    @memcpy(params[4..], public_key);
    return params;
}

/// TLS 1.2 signs `client_random || server_random || params` (RFC 4492 section
/// 5.4). The caller owns the result.
pub fn serverKeyExchangeSignedData(
    gpa: std.mem.Allocator,
    params: []const u8,
    client_random: *const [32]u8,
    server_random: *const [32]u8,
) Error![]u8 {
    const data = try gpa.alloc(u8, 64 + params.len);
    @memcpy(data[0..32], client_random);
    @memcpy(data[32..64], server_random);
    @memcpy(data[64..], params);
    return data;
}

/// Builds a ServerKeyExchange body signed with ECDSA P-256 / SHA-256. The
/// signature is DER encoded, as TLS expects for ECDSA.
pub fn buildSignedServerKeyExchange(
    gpa: std.mem.Allocator,
    key_pair: EcdsaKeyPair,
    named_curve_value: u16,
    public_key: []const u8,
    client_random: *const [32]u8,
    server_random: *const [32]u8,
) Error![]u8 {
    const params = try buildServerKeyExchangeParams(
        gpa,
        curve_type.named_curve,
        named_curve_value,
        public_key,
    );
    defer gpa.free(params);

    const signed_data = try serverKeyExchangeSignedData(gpa, params, client_random, server_random);
    defer gpa.free(signed_data);

    const signature = key_pair.sign(signed_data, null) catch return error.InvalidMessage;
    var der_buffer: [EcdsaSignature.der_encoded_length_max]u8 = undefined;
    const der = signature.toDer(&der_buffer);

    const body = try gpa.alloc(u8, params.len + 4 + der.len);
    errdefer gpa.free(body);
    @memcpy(body[0..params.len], params);

    const offset = params.len;
    body[offset] = signature_scheme.hash_sha256;
    body[offset + 1] = signature_scheme.ecdsa;
    writeU16(body[offset + 2 ..][0..2], @intCast(der.len));
    @memcpy(body[offset + 4 ..][0..der.len], der);
    return body;
}

pub fn parseServerKeyExchange(gpa: std.mem.Allocator, body: []const u8) Error!ServerKeyExchange {
    if (body.len < 8) return error.Truncated;
    if (body[0] != curve_type.named_curve) return error.InvalidMessage;

    const key_length = body[3];
    const params_length = 4 + @as(usize, key_length);
    if (body.len < params_length + 4) return error.Truncated;

    const signature_length = readU16(body[params_length + 2 ..][0..2]);
    if (body.len != params_length + 4 + signature_length) return error.InvalidLength;

    const public_key = try gpa.dupe(u8, body[4..params_length]);
    errdefer gpa.free(public_key);
    const signature = try gpa.dupe(u8, body[params_length + 4 ..][0..signature_length]);
    errdefer gpa.free(signature);
    const params = try gpa.dupe(u8, body[0..params_length]);

    return .{
        .curve_type = body[0],
        .named_curve = readU16(body[1..3]),
        .public_key = public_key,
        .hash_algorithm = body[params_length],
        .signature_algorithm = body[params_length + 1],
        .signature = signature,
        .params = params,
    };
}

/// Verifies the ServerKeyExchange signature. Only ECDSA P-256 / SHA-256 is
/// accepted, matching the profile this module builds.
pub fn verifyServerKeyExchange(
    gpa: std.mem.Allocator,
    exchange: *const ServerKeyExchange,
    public_key: EcdsaPublicKey,
    client_random: *const [32]u8,
    server_random: *const [32]u8,
) bool {
    if (exchange.hash_algorithm != signature_scheme.hash_sha256) return false;
    if (exchange.signature_algorithm != signature_scheme.ecdsa) return false;

    const signed_data = serverKeyExchangeSignedData(
        gpa,
        exchange.params,
        client_random,
        server_random,
    ) catch return false;
    defer gpa.free(signed_data);

    const signature = EcdsaSignature.fromDer(exchange.signature) catch return false;
    signature.verify(signed_data, public_key) catch return false;
    return true;
}

// ---------------------------------------------------------------------------
// CertificateVerify (TLS 1.2 section 7.4.8)
// ---------------------------------------------------------------------------

pub const CertificateVerify = struct {
    hash_algorithm: u8,
    signature_algorithm: u8,
    /// DER-encoded ECDSA signature over the transcript hash.
    signature: []u8,

    pub fn deinit(self: *CertificateVerify, gpa: std.mem.Allocator) void {
        gpa.free(self.signature);
        self.* = undefined;
    }
};

/// Signs the SHA-256 digest of the handshake transcript. TLS 1.2 signs the
/// hash rather than the raw messages, so ECDSA uses its prehashed entry point.
pub fn buildCertificateVerify(
    gpa: std.mem.Allocator,
    key_pair: EcdsaKeyPair,
    transcript_hash: *const [32]u8,
) Error![]u8 {
    const signature = key_pair.signPrehashed(transcript_hash.*, null) catch return error.InvalidMessage;
    var signature_buffer: [EcdsaSignature.der_encoded_length_max]u8 = undefined;
    const signature_der = signature.toDer(&signature_buffer);

    const body = try gpa.alloc(u8, 4 + signature_der.len);
    body[0] = signature_scheme.hash_sha256;
    body[1] = signature_scheme.ecdsa;
    writeU16(body[2..4], @intCast(signature_der.len));
    @memcpy(body[4..], signature_der);
    return body;
}

pub fn parseCertificateVerify(gpa: std.mem.Allocator, body: []const u8) Error!CertificateVerify {
    if (body.len < 4) return error.Truncated;
    const signature_length = readU16(body[2..4]);
    if (body.len != 4 + signature_length) return error.InvalidLength;

    return .{
        .hash_algorithm = body[0],
        .signature_algorithm = body[1],
        .signature = try gpa.dupe(u8, body[4..][0..signature_length]),
    };
}

pub fn verifyCertificateVerify(
    verify: *const CertificateVerify,
    public_key: EcdsaPublicKey,
    transcript_hash: *const [32]u8,
) bool {
    if (verify.hash_algorithm != signature_scheme.hash_sha256) return false;
    if (verify.signature_algorithm != signature_scheme.ecdsa) return false;

    const signature = EcdsaSignature.fromDer(verify.signature) catch return false;
    signature.verifyPrehashed(transcript_hash.*, public_key) catch return false;
    return true;
}

// ---------------------------------------------------------------------------
// Certificate message framing (TLS 1.2 section 7.4.2)
// ---------------------------------------------------------------------------

/// Builds a Certificate handshake body: a 3-byte total length followed by one
/// 3-byte length plus DER blob per certificate.
pub fn buildCertificateMessage(gpa: std.mem.Allocator, certificates: []const []const u8) Error![]u8 {
    var total: usize = 0;
    for (certificates) |certificate| {
        if (certificate.len > 0xFF_FFFF) return error.TooLarge;
        total += 3 + certificate.len;
    }
    if (total > 0xFF_FFFF) return error.TooLarge;

    const out = try gpa.alloc(u8, 3 + total);
    errdefer gpa.free(out);
    writeU24(out[0..3], @intCast(total));

    var offset: usize = 3;
    for (certificates) |certificate| {
        writeU24(out[offset..][0..3], @intCast(certificate.len));
        offset += 3;
        @memcpy(out[offset..][0..certificate.len], certificate);
        offset += certificate.len;
    }
    return out;
}

/// Parses a Certificate body into owned DER copies. Free with
/// `deinitCertificateMessage`.
pub fn parseCertificateMessage(gpa: std.mem.Allocator, body: []const u8) Error![]const []u8 {
    if (body.len < 3) return error.Truncated;
    const total = readU24(body[0..3]);
    if (3 + @as(usize, total) != body.len) return error.InvalidLength;

    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |certificate| gpa.free(certificate);
        list.deinit(gpa);
    }

    var offset: usize = 3;
    while (offset < body.len) {
        if (offset + 3 > body.len) return error.Truncated;
        const length = readU24(body[offset..][0..3]);
        offset += 3;
        if (offset + length > body.len) return error.Truncated;
        try list.append(gpa, try gpa.dupe(u8, body[offset..][0..length]));
        offset += length;
    }

    return list.toOwnedSlice(gpa);
}

pub fn deinitCertificateMessage(gpa: std.mem.Allocator, certificates: []const []u8) void {
    for (certificates) |certificate| gpa.free(certificate);
    gpa.free(certificates);
}

// ---------------------------------------------------------------------------
// Extensions
// ---------------------------------------------------------------------------

pub const Extension = struct {
    kind: u16,
    data: []const u8,
};

/// Parses a raw extension block (the bytes after the two-byte total length).
pub fn parseExtensions(gpa: std.mem.Allocator, block: []const u8) Error![]Extension {
    var list: std.ArrayList(Extension) = .empty;
    errdefer list.deinit(gpa);

    var offset: usize = 0;
    while (offset < block.len) {
        if (offset + 4 > block.len) return error.Truncated;
        const kind = readU16(block[offset..][0..2]);
        const length = readU16(block[offset + 2 ..][0..2]);
        offset += 4;
        if (offset + length > block.len) return error.Truncated;
        try list.append(gpa, .{ .kind = kind, .data = block[offset..][0..length] });
        offset += length;
    }
    return list.toOwnedSlice(gpa);
}

pub const ExtensionInput = struct {
    kind: u16,
    data: []const u8,
};

/// Builds an extension block including the leading two-byte total length.
pub fn buildExtensionBlock(gpa: std.mem.Allocator, extensions: []const ExtensionInput) Error![]u8 {
    var total: usize = 2;
    for (extensions) |extension| {
        if (extension.data.len > 0xFFFF) return error.TooLarge;
        total += 4 + extension.data.len;
    }
    if (total - 2 > 0xFFFF) return error.TooLarge;

    const block = try gpa.alloc(u8, total);
    writeU16(block[0..2], @intCast(total - 2));

    var offset: usize = 2;
    for (extensions) |extension| {
        writeU16(block[offset..][0..2], extension.kind);
        writeU16(block[offset + 2 ..][0..2], @intCast(extension.data.len));
        @memcpy(block[offset + 4 ..][0..extension.data.len], extension.data);
        offset += 4 + extension.data.len;
    }
    return block;
}

pub fn findExtension(extensions: []const Extension, kind: u16) ?[]const u8 {
    for (extensions) |extension| {
        if (extension.kind == kind) return extension.data;
    }
    return null;
}

/// supported_groups: two-byte list length followed by two-byte group ids.
pub fn supportedGroupsData(gpa: std.mem.Allocator, groups: []const u16) Error![]u8 {
    if (groups.len > 0x7FFF) return error.TooLarge;
    const data = try gpa.alloc(u8, 2 + groups.len * 2);
    writeU16(data[0..2], @intCast(groups.len * 2));
    for (groups, 0..) |group, index| {
        writeU16(data[2 + index * 2 ..][0..2], group);
    }
    return data;
}

/// ec_point_formats: one-byte list length followed by format ids.
pub fn ecPointFormatsData(gpa: std.mem.Allocator, formats: []const u8) Error![]u8 {
    if (formats.len > 255) return error.TooLarge;
    const data = try gpa.alloc(u8, 1 + formats.len);
    data[0] = @intCast(formats.len);
    @memcpy(data[1..], formats);
    return data;
}

/// use_srtp: two-byte profile list length, profiles, one-byte MKI length, MKI.
pub fn useSrtpData(gpa: std.mem.Allocator, profiles: []const u16, mki: []const u8) Error![]u8 {
    if (profiles.len > 0x7FFF or mki.len > 255) return error.TooLarge;
    const data = try gpa.alloc(u8, 2 + profiles.len * 2 + 1 + mki.len);
    writeU16(data[0..2], @intCast(profiles.len * 2));
    for (profiles, 0..) |profile, index| {
        writeU16(data[2 + index * 2 ..][0..2], profile);
    }
    const mki_offset = 2 + profiles.len * 2;
    data[mki_offset] = @intCast(mki.len);
    @memcpy(data[mki_offset + 1 ..][0..mki.len], mki);
    return data;
}

// ---------------------------------------------------------------------------
// Key schedule (TLS 1.2 PRF with SHA-256)
// ---------------------------------------------------------------------------

/// P_SHA256: the TLS 1.2 pseudo-random function over a given seed. The caller
/// passes `label || seed` (see `prf`).
fn pHashSha256Parts(
    out: []u8,
    secret: []const u8,
    first: []const u8,
    second: []const u8,
) void {
    var a: [32]u8 = undefined;
    var seed_ctx = HmacSha256.init(secret);
    seed_ctx.update(first);
    seed_ctx.update(second);
    seed_ctx.final(&a);

    var offset: usize = 0;
    while (offset < out.len) {
        var block_ctx = HmacSha256.init(secret);
        block_ctx.update(&a);
        block_ctx.update(first);
        block_ctx.update(second);
        var block: [32]u8 = undefined;
        block_ctx.final(&block);

        const take: usize = @min(out.len - offset, block.len);
        @memcpy(out[offset..][0..take], block[0..take]);
        offset += take;

        var next_ctx = HmacSha256.init(secret);
        next_ctx.update(&a);
        next_ctx.final(&a);
    }
}

pub fn pHashSha256(out: []u8, secret: []const u8, seed: []const u8) void {
    pHashSha256Parts(out, secret, &.{}, seed);
}

pub fn prf(out: []u8, secret: []const u8, label: []const u8, seed: []const u8) void {
    pHashSha256Parts(out, secret, label, seed);
}

/// DTLS 1.2 master secret: PRF(pre_master_secret, "master secret",
/// client_random || server_random).
pub fn masterSecret(
    pre_master: []const u8,
    client_random: *const [32]u8,
    server_random: *const [32]u8,
) [master_secret_length]u8 {
    var seed: [64]u8 = undefined;
    @memcpy(seed[0..32], client_random);
    @memcpy(seed[32..64], server_random);

    var out: [master_secret_length]u8 = undefined;
    prf(&out, pre_master, "master secret", &seed);
    return out;
}

pub const KeyBlock = struct {
    client_write_key: [aead_key_length]u8,
    server_write_key: [aead_key_length]u8,
    client_write_iv: [aead_iv_length]u8,
    server_write_iv: [aead_iv_length]u8,
};

/// TLS 1.2 AEAD key block: client key, server key, client IV, server IV.
/// There are no MAC keys when the cipher suite is AEAD.
pub fn keyBlock(
    master: *const [master_secret_length]u8,
    client_random: *const [32]u8,
    server_random: *const [32]u8,
) KeyBlock {
    var seed: [64]u8 = undefined;
    @memcpy(seed[0..32], server_random);
    @memcpy(seed[32..64], client_random);

    var raw: [40]u8 = undefined;
    prf(&raw, master, "key expansion", &seed);

    var block: KeyBlock = undefined;
    @memcpy(&block.client_write_key, raw[0..16]);
    @memcpy(&block.server_write_key, raw[16..32]);
    @memcpy(&block.client_write_iv, raw[32..36]);
    @memcpy(&block.server_write_iv, raw[36..40]);
    return block;
}

/// Finished verify_data: the first 12 bytes of
/// PRF(master_secret, label, Hash(handshake_messages)).
pub fn finishedVerifyData(
    master: *const [master_secret_length]u8,
    label: []const u8,
    transcript_hash: *const [32]u8,
) [finished_length]u8 {
    var out: [finished_length]u8 = undefined;
    prf(&out, master, label, transcript_hash);
    return out;
}

/// Accumulates the DTLS transcript. In DTLS the 12-byte handshake header is
/// part of the transcript, so callers must add whole handshake messages.
pub const Transcript = struct {
    state: Sha256,

    pub fn init() Transcript {
        return .{ .state = Sha256.init(.{}) };
    }

    pub fn add(self: *Transcript, handshake_message: []const u8) void {
        self.state.update(handshake_message);
    }

    pub fn digest(self: *const Transcript) [32]u8 {
        var copy = self.state;
        var out: [32]u8 = undefined;
        copy.final(&out);
        return out;
    }
};

// ---------------------------------------------------------------------------
// Record protection (AES-128-GCM, RFC 5288)
// ---------------------------------------------------------------------------

pub const Keys = struct {
    key: [aead_key_length]u8,
    iv: [aead_iv_length]u8,
};

/// Encrypts a record. The explicit nonce is the 64-bit epoch||sequence value
/// and is written at the start of the fragment, as DTLS requires.
pub fn encryptRecord(
    gpa: std.mem.Allocator,
    keys: Keys,
    epoch: u16,
    sequence: u48,
    content: u8,
    version_value: u16,
    plaintext: []const u8,
) Error![]u8 {
    if (plaintext.len > 0xFFFF - explicit_nonce_length - aead_tag_length) return error.TooLarge;

    const fragment_length = explicit_nonce_length + plaintext.len + aead_tag_length;
    const message = try gpa.alloc(u8, record_header_length + fragment_length);
    errdefer gpa.free(message);

    message[0] = content;
    writeU16(message[1..3], version_value);
    writeU16(message[3..5], epoch);
    writeU48(message[5..11], sequence);
    writeU16(message[11..13], @intCast(fragment_length));

    var explicit: [explicit_nonce_length]u8 = undefined;
    writeU16(explicit[0..2], epoch);
    writeU48(explicit[2..8], sequence);
    @memcpy(message[record_header_length..][0..explicit_nonce_length], &explicit);

    const nonce = buildNonce(keys.iv, explicit);
    const aad = buildAad(explicit, content, version_value, plaintext.len);

    var tag: [aead_tag_length]u8 = undefined;
    const body = message[record_header_length + explicit_nonce_length ..];
    Aes128Gcm.encrypt(body[0..plaintext.len], &tag, plaintext, &aad, nonce, keys.key);
    @memcpy(body[plaintext.len..][0..aead_tag_length], &tag);

    return message;
}

pub fn decryptRecord(
    gpa: std.mem.Allocator,
    keys: Keys,
    record: Record,
) Error![]u8 {
    if (record.fragment.len < explicit_nonce_length + aead_tag_length) return error.Truncated;

    const explicit = record.fragment[0..explicit_nonce_length];
    var expected: [explicit_nonce_length]u8 = undefined;
    writeU16(expected[0..2], record.epoch);
    writeU48(expected[2..8], record.sequence);
    if (!std.mem.eql(u8, explicit, &expected)) return error.InvalidMessage;

    const ciphertext_length = record.fragment.len - explicit_nonce_length - aead_tag_length;
    const ciphertext = record.fragment[explicit_nonce_length..][0..ciphertext_length];
    var tag: [aead_tag_length]u8 = undefined;
    @memcpy(&tag, record.fragment[explicit_nonce_length + ciphertext_length ..][0..aead_tag_length]);

    const nonce = buildNonce(keys.iv, explicit.*);
    const aad = buildAad(explicit.*, record.content_type, record.version, ciphertext_length);

    const plaintext = try gpa.alloc(u8, ciphertext_length);
    errdefer gpa.free(plaintext);
    try Aes128Gcm.decrypt(plaintext, ciphertext, tag, &aad, nonce, keys.key);
    return plaintext;
}

fn buildNonce(iv: [aead_iv_length]u8, explicit: [explicit_nonce_length]u8) [12]u8 {
    var nonce: [12]u8 = undefined;
    @memcpy(nonce[0..4], &iv);
    @memcpy(nonce[4..12], &explicit);
    return nonce;
}

fn buildAad(
    explicit: [explicit_nonce_length]u8,
    content: u8,
    version_value: u16,
    plaintext_length: usize,
) [13]u8 {
    var aad: [13]u8 = undefined;
    @memcpy(aad[0..8], &explicit);
    aad[8] = content;
    writeU16(aad[9..11], version_value);
    writeU16(aad[11..13], @intCast(plaintext_length));
    return aad;
}

// ---------------------------------------------------------------------------
// ECDHE
// ---------------------------------------------------------------------------

pub const ecdhe = struct {
    pub const key_length = 32;

    pub fn generate(io: std.Io) X25519.KeyPair {
        return X25519.KeyPair.generate(io);
    }

    pub fn preMasterSecret(secret_key: [32]u8, peer_public: [32]u8) Error![32]u8 {
        return X25519.scalarmult(secret_key, peer_public) catch error.InvalidMessage;
    }
};

// ---------------------------------------------------------------------------
// Big-endian helpers
// ---------------------------------------------------------------------------

fn readU16(data: *const [2]u8) u16 {
    return std.mem.readInt(u16, data, .big);
}

fn writeU16(dest: *[2]u8, value: u16) void {
    std.mem.writeInt(u16, dest, value, .big);
}

fn readU24(data: *const [3]u8) u24 {
    return (@as(u24, data[0]) << 16) | (@as(u24, data[1]) << 8) | data[2];
}

fn writeU24(dest: *[3]u8, value: u24) void {
    dest[0] = @truncate(value >> 16);
    dest[1] = @truncate(value >> 8);
    dest[2] = @truncate(value);
}

fn readU48(data: *const [6]u8) u48 {
    var value: u48 = 0;
    for (data) |byte| {
        value = (value << 8) | byte;
    }
    return value;
}

fn writeU48(dest: *[6]u8, value: u48) void {
    var remaining = value;
    var index: usize = 6;
    while (index > 0) {
        index -= 1;
        dest[index] = @truncate(remaining);
        remaining >>= 8;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectHex(expected_hex: []const u8, actual: []const u8) !void {
    var buffer: [256]u8 = undefined;
    const expected = try std.fmt.hexToBytes(buffer[0 .. expected_hex.len / 2], expected_hex);
    try std.testing.expectEqualSlices(u8, expected, actual);
}

test "record header round trips" {
    const gpa = std.testing.allocator;
    const message = try buildRecord(gpa, content_type.handshake, 0, 7, protocol_version.dtls1_2, "hello");
    defer gpa.free(message);

    try std.testing.expectEqual(@as(u8, 22), message[0]);
    try std.testing.expectEqual(@as(u8, 0xFE), message[1]);
    try std.testing.expectEqual(@as(u8, 0xFD), message[2]);
    try std.testing.expectEqual(@as(u8, 0x00), message[3]);
    try std.testing.expectEqual(@as(u8, 0x05), message[12]);

    const records = try parseRecords(gpa, message);
    defer gpa.free(records);
    try std.testing.expectEqual(@as(usize, 1), records.len);
    try std.testing.expectEqual(content_type.handshake, records[0].content_type);
    try std.testing.expectEqual(@as(u16, 0), records[0].epoch);
    try std.testing.expectEqual(@as(u48, 7), records[0].sequence);
    try std.testing.expectEqualStrings("hello", records[0].fragment);
}

test "multiple records parse in order" {
    const gpa = std.testing.allocator;
    const first = try buildRecord(gpa, content_type.handshake, 0, 0, protocol_version.dtls1_2, "a");
    defer gpa.free(first);
    const second = try buildRecord(gpa, content_type.application_data, 1, 9, protocol_version.dtls1_2, "bcd");
    defer gpa.free(second);

    const parts = [_][]const u8{ first, second };
    const joined = try std.mem.concat(gpa, u8, &parts);
    defer gpa.free(joined);

    const records = try parseRecords(gpa, joined);
    defer gpa.free(records);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqual(@as(u16, 1), records[1].epoch);
    try std.testing.expectEqual(@as(u48, 9), records[1].sequence);
    try std.testing.expectEqualStrings("bcd", records[1].fragment);
}

test "truncated and invalid records are rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.Truncated, parseRecords(gpa, "short"));

    const bad_version = [_]u8{
        22, 0x03, 0x03, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    };
    try std.testing.expectError(error.InvalidVersion, parseRecords(gpa, &bad_version));

    const bad_length = [_]u8{
        22, 0xFE, 0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, 1, 2,
    };
    try std.testing.expectError(error.Truncated, parseRecords(gpa, &bad_length));
}

test "handshake framing round trips" {
    const gpa = std.testing.allocator;
    const message = try buildHandshake(gpa, handshake_type.client_hello, 3, "body");
    defer gpa.free(message);

    try std.testing.expectEqual(@as(u8, 1), message[0]);
    try std.testing.expectEqual(@as(u8, 0), message[1]);
    try std.testing.expectEqual(@as(u8, 0), message[2]);
    try std.testing.expectEqual(@as(u8, 4), message[3]);
    try std.testing.expectEqual(@as(u8, 0), message[4]);
    try std.testing.expectEqual(@as(u8, 3), message[5]);

    const parsed = try parseHandshake(message);
    try std.testing.expectEqual(handshake_type.client_hello, parsed.msg_type);
    try std.testing.expectEqual(@as(u16, 3), parsed.message_seq);
    try std.testing.expectEqual(@as(u24, 4), parsed.body_length);
    try std.testing.expectEqual(@as(u24, 0), parsed.fragment_offset);
    try std.testing.expectEqualStrings("body", parsed.body);
}

test "handshake fragments are reported without reassembly" {
    const header = [_]u8{
        handshake_type.client_hello,
        0,
        0,
        8,
        0,
        1,
        0,
        0,
        4,
        0,
        0,
        4,
    };
    var buffer: [16]u8 = undefined;
    @memcpy(buffer[0..12], &header);
    @memcpy(buffer[12..16], "tail");

    const parsed = try parseHandshake(&buffer);
    try std.testing.expectEqual(@as(u24, 8), parsed.body_length);
    try std.testing.expectEqual(@as(u24, 4), parsed.fragment_offset);
    try std.testing.expectEqual(@as(u24, 4), parsed.fragment_length);

    const bad = [_]u8{
        handshake_type.client_hello,
        0,
        0,
        4,
        0,
        0,
        0,
        0,
        4,
        0,
        0,
        4,
        1,
        2,
        3,
        4,
    };
    try std.testing.expectError(error.InvalidLength, parseHandshake(&bad));
}

test "fragmented handshake reassembles out of order" {
    const gpa = std.testing.allocator;
    var body: [300]u8 = undefined;
    for (&body, 0..) |*byte, index| byte.* = @truncate(index);

    const fragments = try buildHandshakeFragments(
        gpa,
        handshake_type.client_hello,
        7,
        &body,
        128,
    );
    defer deinitFragments(gpa, fragments);
    try std.testing.expectEqual(@as(usize, 3), fragments.len);

    var reassembler = HandshakeReassembler.init(gpa, 4096);
    defer reassembler.deinit();

    for ([_]usize{ 2, 0, 1 }) |index| {
        const message = try parseHandshake(fragments[index]);
        try reassembler.add(message);
        const done = reassembler.next();
        if (index != 1) {
            try std.testing.expect(done == null);
            continue;
        }
        try std.testing.expect(done != null);
        defer gpa.free(done.?);
        try std.testing.expectEqual(handshake_header_length + body.len, done.?.len);
        try std.testing.expectEqual(@as(u8, handshake_type.client_hello), done.?[0]);
        try std.testing.expectEqual(@as(u16, 7), (@as(u16, done.?[4]) << 8) | done.?[5]);
        try std.testing.expectEqualSlices(u8, &body, done.?[handshake_header_length..]);
    }
    try std.testing.expect(reassembler.next() == null);
}

test "overlapping and duplicate fragments fill each byte once" {
    const gpa = std.testing.allocator;
    var body: [200]u8 = undefined;
    for (&body, 0..) |*byte, index| byte.* = @truncate(index *% 7);

    const first = try buildHandshakeFragment(gpa, handshake_type.certificate, 0, body.len, 0, body[0..150]);
    defer gpa.free(first);
    const second = try buildHandshakeFragment(gpa, handshake_type.certificate, 0, body.len, 100, body[100..200]);
    defer gpa.free(second);

    var reassembler = HandshakeReassembler.init(gpa, 4096);
    defer reassembler.deinit();

    try reassembler.add(try parseHandshake(first));
    try std.testing.expect(reassembler.next() == null);
    try reassembler.add(try parseHandshake(second));

    const done = reassembler.next();
    try std.testing.expect(done != null);
    defer gpa.free(done.?);
    try std.testing.expectEqualSlices(u8, &body, done.?[handshake_header_length..]);
}

test "reassembly rejects inconsistent fragments and bounds" {
    const gpa = std.testing.allocator;
    const body: [120]u8 = @splat(0x5a);

    var reassembler = HandshakeReassembler.init(gpa, 4096);
    defer reassembler.deinit();

    const base = try buildHandshakeFragment(gpa, handshake_type.certificate, 0, 100, 0, body[0..50]);
    defer gpa.free(base);
    try reassembler.add(try parseHandshake(base));

    // Same sequence, different total length.
    const wrong_total = try buildHandshakeFragment(gpa, handshake_type.certificate, 0, 120, 50, body[50..100]);
    defer gpa.free(wrong_total);
    try std.testing.expectError(error.InvalidMessage, reassembler.add(try parseHandshake(wrong_total)));

    // Same sequence and total, different message type.
    const wrong_type = try buildHandshakeFragment(gpa, handshake_type.client_hello, 0, 100, 50, body[50..100]);
    defer gpa.free(wrong_type);
    try std.testing.expectError(error.InvalidMessage, reassembler.add(try parseHandshake(wrong_type)));

    // A single message may not exceed the configured bound.
    var small = HandshakeReassembler.init(gpa, 64);
    defer small.deinit();
    const too_big = try buildHandshakeFragment(gpa, handshake_type.certificate, 0, 100, 0, body[0..50]);
    defer gpa.free(too_big);
    try std.testing.expectError(error.TooLarge, small.add(try parseHandshake(too_big)));

    // Only one incomplete message may be buffered when max_pending is 1.
    var limited = HandshakeReassembler.init(gpa, 4096);
    defer limited.deinit();
    limited.max_pending = 1;
    try limited.add(try parseHandshake(base));
    const other = try buildHandshakeFragment(gpa, handshake_type.certificate, 1, 100, 0, body[0..50]);
    defer gpa.free(other);
    try std.testing.expectError(error.ReassemblyFull, limited.add(try parseHandshake(other)));
}

test "completed handshake messages are delivered in sequence order" {
    const gpa = std.testing.allocator;
    var reassembler = HandshakeReassembler.init(gpa, 4096);
    defer reassembler.deinit();

    const zero = try buildHandshake(gpa, handshake_type.client_hello, 0, "zero");
    defer gpa.free(zero);
    const one = try buildHandshake(gpa, handshake_type.server_hello, 1, "one");
    defer gpa.free(one);
    const two = try buildHandshake(gpa, handshake_type.finished, 2, "two");
    defer gpa.free(two);

    try reassembler.add(try parseHandshake(zero));
    const first = reassembler.next().?;
    defer gpa.free(first);
    try std.testing.expectEqualStrings("zero", first[handshake_header_length..]);

    // Message 2 completes while 1 is missing: hold it back.
    try reassembler.add(try parseHandshake(two));
    try std.testing.expect(reassembler.next() == null);

    try reassembler.add(try parseHandshake(one));
    const second = reassembler.next().?;
    defer gpa.free(second);
    const third = reassembler.next().?;
    defer gpa.free(third);
    try std.testing.expectEqualStrings("one", second[handshake_header_length..]);
    try std.testing.expectEqualStrings("two", third[handshake_header_length..]);
    try std.testing.expect(reassembler.next() == null);
}

test "flight timer doubles its timeout and stops at the retry cap" {
    var flight: Flight = .{};
    flight.arm(0);

    try std.testing.expect(!flight.expired(999));
    try std.testing.expect(flight.expired(1000));
    try std.testing.expect(flight.noteRetransmit(1000));
    try std.testing.expectEqual(@as(u8, 1), flight.retries);
    try std.testing.expectEqual(@as(u32, 2000), flight.timeout_ms);
    try std.testing.expectEqual(@as(u64, 3000), flight.deadline_ms);

    try std.testing.expect(!flight.expired(2999));
    try std.testing.expect(flight.expired(3000));

    // The timeout is capped so a slow peer does not wait forever.
    var capped: Flight = .{ .initial_timeout_ms = 40_000 };
    capped.arm(0);
    try std.testing.expect(capped.noteRetransmit(40_000));
    try std.testing.expectEqual(capped.max_timeout_ms, capped.timeout_ms);

    // The default budget is six retransmissions.
    var budget: Flight = .{};
    budget.arm(0);
    var now: u64 = 0;
    var count: usize = 0;
    while (count < 6) : (count += 1) {
        now += @as(u64, budget.timeout_ms);
        try std.testing.expect(budget.expired(now));
        try std.testing.expect(budget.noteRetransmit(now));
    }
    now += @as(u64, budget.timeout_ms);
    try std.testing.expect(!budget.noteRetransmit(now));
    try std.testing.expectEqual(@as(u8, 6), budget.retries);

    budget.reset();
    try std.testing.expectEqual(@as(u32, 1000), budget.timeout_ms);
    try std.testing.expect(!budget.expired(0));
}

test "ClientHello round trips with cookie and extensions" {
    const gpa = std.testing.allocator;

    const groups = [_]u16{named_group.x25519};
    const groups_data = try supportedGroupsData(gpa, &groups);
    defer gpa.free(groups_data);
    const formats_data = try ecPointFormatsData(gpa, &[_]u8{0});
    defer gpa.free(formats_data);

    const extension_inputs = [_]ExtensionInput{
        .{ .kind = extension_type.supported_groups, .data = groups_data },
        .{ .kind = extension_type.ec_point_formats, .data = formats_data },
    };
    const extension_block = try buildExtensionBlock(gpa, &extension_inputs);
    defer gpa.free(extension_block);

    const suites = [_]u16{ cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256, cipher_suite.ecdhe_rsa_aes_128_gcm_sha256 };
    const random: [32]u8 = @splat(0x42);
    const body = try buildClientHello(gpa, .{
        .random = random,
        .session_id = &[_]u8{ 1, 2, 3, 4 },
        .cookie = "cookie-1234",
        .cipher_suites = &suites,
        .extensions = extension_block[2..],
    });
    defer gpa.free(body);

    var parsed = try parseClientHello(gpa, body);
    defer parsed.deinit(gpa);

    try std.testing.expectEqual(protocol_version.dtls1_2, parsed.version);
    try std.testing.expectEqualSlices(u8, &random, &parsed.random);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4 }, parsed.session_id);
    try std.testing.expectEqualStrings("cookie-1234", parsed.cookie);
    try std.testing.expectEqualSlices(u16, &suites, parsed.cipher_suites);
    try std.testing.expectEqualSlices(u8, &[_]u8{0}, parsed.compression_methods);

    const extensions = try parseExtensions(gpa, parsed.extensions);
    defer gpa.free(extensions);
    try std.testing.expectEqual(@as(usize, 2), extensions.len);
    try std.testing.expectEqualSlices(u8, groups_data, findExtension(extensions, extension_type.supported_groups).?);
    try std.testing.expect(findExtension(extensions, extension_type.use_srtp) == null);
}

test "ServerHello and HelloVerifyRequest round trip" {
    const gpa = std.testing.allocator;

    const random: [32]u8 = @splat(0x99);
    const hello_body = try buildServerHello(gpa, .{
        .random = random,
        .session_id = "sid",
        .cipher_suite = cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256,
    });
    defer gpa.free(hello_body);

    var hello = try parseServerHello(gpa, hello_body);
    defer hello.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &random, &hello.random);
    try std.testing.expectEqualStrings("sid", hello.session_id);
    try std.testing.expectEqual(cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256, hello.cipher_suite);
    try std.testing.expectEqual(@as(u8, 0), hello.compression_method);

    const cookie = "0123456789abcdef";
    const verify_body = try buildHelloVerifyRequest(gpa, protocol_version.dtls1_2, cookie);
    defer gpa.free(verify_body);

    var verify = try parseHelloVerifyRequest(gpa, verify_body);
    defer verify.deinit(gpa);
    try std.testing.expectEqual(protocol_version.dtls1_2, verify.version);
    try std.testing.expectEqualStrings(cookie, verify.cookie);
}

test "extension block parsing rejects a truncated body" {
    const gpa = std.testing.allocator;
    const broken = [_]u8{ 0x00, 0x0A, 0x00, 0x08, 0x00 };
    try std.testing.expectError(error.Truncated, parseExtensions(gpa, &broken));
}

test "X25519 matches the RFC 7748 vector" {
    const alice_secret = [_]u8{
        0x77, 0x07, 0x6d, 0x0a, 0x73, 0x18, 0xa5, 0x7d,
        0x3c, 0x16, 0xc1, 0x72, 0x51, 0xb2, 0x66, 0x45,
        0xdf, 0x4c, 0x2f, 0x87, 0xeb, 0xc0, 0x99, 0x2a,
        0xb1, 0x77, 0xfb, 0xa5, 0x1d, 0xb9, 0x2c, 0x2a,
    };
    const bob_secret = [_]u8{
        0x5d, 0xab, 0x08, 0x7e, 0x62, 0x4a, 0x8a, 0x4b,
        0x79, 0xe1, 0x7f, 0x8b, 0x83, 0x80, 0x0e, 0xe6,
        0x6f, 0x3b, 0xb1, 0x29, 0x26, 0x18, 0xb6, 0xfd,
        0x1c, 0x2f, 0x8b, 0x27, 0xff, 0x88, 0xe0, 0xeb,
    };

    const alice_public = X25519.recoverPublicKey(alice_secret);
    const bob_public = X25519.recoverPublicKey(bob_secret);
    try expectHex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a", &alice_public);
    try expectHex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f", &bob_public);

    const shared_a = try ecdhe.preMasterSecret(alice_secret, bob_public);
    const shared_b = try ecdhe.preMasterSecret(bob_secret, alice_public);
    try expectHex("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742", &shared_a);
    try std.testing.expectEqualSlices(u8, &shared_a, &shared_b);
}

test "P_SHA256 matches the Python cross-check" {
    var pre_master: [32]u8 = undefined;
    for (&pre_master, 0..) |*byte, index| byte.* = @intCast(index);

    const client_random = hexToArray(32, "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff");
    const server_random = hexToArray(32, "ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100");

    const master = masterSecret(&pre_master, &client_random, &server_random);
    try expectHex(
        "b3f78905136d144fa8611f5d5301efac7506990be511d786575236b8d45d0e71a8217402f24e5193638ce4f64cabc165",
        &master,
    );

    const block = keyBlock(&master, &client_random, &server_random);
    try expectHex("49de9e20b231237323270f154466f64a", &block.client_write_key);
    try expectHex("ccc957aed010ea810615799c11fe4f87", &block.server_write_key);
    try expectHex("056a550d", &block.client_write_iv);
    try expectHex("9919b16a", &block.server_write_iv);

    var transcript_hash: [32]u8 = undefined;
    Sha256.hash("transcript", &transcript_hash, .{});
    const client_finished = finishedVerifyData(&master, "client finished", &transcript_hash);
    const server_finished = finishedVerifyData(&master, "server finished", &transcript_hash);
    try expectHex("43f80b075aaca40454df1298", &client_finished);
    try expectHex("f247a18aa0946d097d003bbf", &server_finished);
}

test "AES-128-GCM record matches the Node cross-check" {
    const gpa = std.testing.allocator;
    const keys = Keys{
        .key = hexToArray(16, "000102030405060708090a0b0c0d0e0f"),
        .iv = hexToArray(4, "a0a1a2a3"),
    };

    const message = try encryptRecord(gpa, keys, 1, 42, content_type.handshake, protocol_version.dtls1_2, "dtls");
    defer gpa.free(message);

    try std.testing.expectEqual(@as(usize, 41), message.len);
    try expectHex("16fefd00010000000000" ++ "2a001c", message[0..13]);
    try expectHex("000100000000002a", message[13..21]);
    try expectHex("b680cfc9", message[21..25]);
    try expectHex("422511f477d78becff17cc4c1257dac5", message[25..41]);

    const records = try parseRecords(gpa, message);
    defer gpa.free(records);
    const plaintext = try decryptRecord(gpa, keys, records[0]);
    defer gpa.free(plaintext);
    try std.testing.expectEqualStrings("dtls", plaintext);
}

test "tampered ciphertext fails authentication" {
    const gpa = std.testing.allocator;
    const keys = Keys{
        .key = hexToArray(16, "000102030405060708090a0b0c0d0e0f"),
        .iv = hexToArray(4, "a0a1a2a3"),
    };

    const message = try encryptRecord(gpa, keys, 1, 42, content_type.application_data, protocol_version.dtls1_2, "payload");
    defer gpa.free(message);
    message[message.len - 1] ^= 0xFF;

    const records = try parseRecords(gpa, message);
    defer gpa.free(records);
    try std.testing.expectError(error.AuthenticationFailed, decryptRecord(gpa, keys, records[0]));

    const wrong_sequence = Record{
        .content_type = records[0].content_type,
        .version = records[0].version,
        .epoch = records[0].epoch,
        .sequence = 43,
        .fragment = records[0].fragment,
    };
    try std.testing.expectError(error.InvalidMessage, decryptRecord(gpa, keys, wrong_sequence));
}

test "transcript hashes whole handshake messages" {
    var transcript = Transcript.init();
    transcript.add("ab");
    transcript.add("c");

    var expected: [32]u8 = undefined;
    Sha256.hash("abc", &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &transcript.digest());
}

fn hexToArray(comptime length: usize, comptime text: []const u8) [length]u8 {
    return comptime blk: {
        var out: [length]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, text) catch @compileError("invalid hex fixture");
        break :blk out;
    };
}

test "PRF accepts labels longer than the old fixed buffer" {
    var label: [100]u8 = @splat('L');
    var seed: [64]u8 = @splat(0x5a);
    var combined: [label.len + seed.len]u8 = undefined;
    @memcpy(combined[0..label.len], &label);
    @memcpy(combined[label.len..], &seed);

    var actual: [48]u8 = undefined;
    var expected: [48]u8 = undefined;
    prf(&actual, "secret", &label, &seed);
    pHashSha256(&expected, "secret", &combined);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "ClientHello and ServerHello reject trailing bytes" {
    const gpa = std.testing.allocator;

    const client = try buildClientHello(gpa, .{
        .random = @splat(0x11),
        .cipher_suites = &.{cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256},
    });
    defer gpa.free(client);
    var client_with_trailing = try gpa.alloc(u8, client.len + 3);
    defer gpa.free(client_with_trailing);
    @memcpy(client_with_trailing[0..client.len], client);
    @memset(client_with_trailing[client.len..], 0);
    try std.testing.expectError(error.InvalidLength, parseClientHello(gpa, client_with_trailing));

    const server = try buildServerHello(gpa, .{
        .random = @splat(0x22),
        .cipher_suite = cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256,
    });
    defer gpa.free(server);
    var server_with_trailing = try gpa.alloc(u8, server.len + 3);
    defer gpa.free(server_with_trailing);
    @memcpy(server_with_trailing[0..server.len], server);
    @memset(server_with_trailing[server.len..], 0);
    try std.testing.expectError(error.InvalidLength, parseServerHello(gpa, server_with_trailing));
}

test "ClientHello parser handles every truncated prefix without panicking" {
    const gpa = std.testing.allocator;
    const valid = try buildClientHello(gpa, .{
        .random = @splat(0x33),
        .cipher_suites = &.{ cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256, cipher_suite.ecdhe_rsa_aes_128_gcm_sha256 },
        .extensions = &.{ 0, 10, 0, 2, 0, 29 },
    });
    defer gpa.free(valid);

    var prefix: usize = 0;
    while (prefix < valid.len) : (prefix += 1) {
        if (parseClientHello(gpa, valid[0..prefix])) |parsed_value| {
            var parsed = parsed_value;
            parsed.deinit(gpa);
        } else |_| {}
    }
}

test "server key exchange signature round trips" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const signing_key = EcdsaKeyPair.generate(io);
    const ecdhe_keys = ecdhe.generate(io);
    const client_random: [32]u8 = @splat(0x11);
    const server_random: [32]u8 = @splat(0x22);

    const body = try buildSignedServerKeyExchange(
        gpa,
        signing_key,
        named_group.x25519,
        &ecdhe_keys.public_key,
        &client_random,
        &server_random,
    );
    defer gpa.free(body);

    var exchange = try parseServerKeyExchange(gpa, body);
    defer exchange.deinit(gpa);

    try std.testing.expectEqual(@as(u8, curve_type.named_curve), exchange.curve_type);
    try std.testing.expectEqual(@as(u16, named_group.x25519), exchange.named_curve);
    try std.testing.expectEqualSlices(u8, &ecdhe_keys.public_key, exchange.public_key);
    try std.testing.expectEqual(@as(u8, signature_scheme.hash_sha256), exchange.hash_algorithm);
    try std.testing.expectEqual(@as(u8, signature_scheme.ecdsa), exchange.signature_algorithm);
    try std.testing.expect(verifyServerKeyExchange(gpa, &exchange, signing_key.public_key, &client_random, &server_random));

    // Changing the randoms, the params or the signing key breaks the check.
    const other_random: [32]u8 = @splat(0x33);
    try std.testing.expect(!verifyServerKeyExchange(gpa, &exchange, signing_key.public_key, &other_random, &server_random));

    const tampered = try gpa.dupe(u8, body);
    defer gpa.free(tampered);
    tampered[4] ^= 0x01;
    var tampered_exchange = try parseServerKeyExchange(gpa, tampered);
    defer tampered_exchange.deinit(gpa);
    try std.testing.expect(!verifyServerKeyExchange(gpa, &tampered_exchange, signing_key.public_key, &client_random, &server_random));

    const other_key = EcdsaKeyPair.generate(io);
    try std.testing.expect(!verifyServerKeyExchange(gpa, &exchange, other_key.public_key, &client_random, &server_random));
}

test "server key exchange parsing rejects bad framing" {
    const gpa = std.testing.allocator;

    try std.testing.expectError(error.Truncated, parseServerKeyExchange(gpa, &[_]u8{ 3, 0 }));

    var body: [12]u8 = @splat(0);
    body[0] = curve_type.named_curve;
    body[2] = @truncate(named_group.x25519);
    body[3] = 32; // claims a 32-byte key, but the body ends here
    try std.testing.expectError(error.Truncated, parseServerKeyExchange(gpa, &body));

    body[0] = 1; // only named_curve is supported
    try std.testing.expectError(error.InvalidMessage, parseServerKeyExchange(gpa, &body));
}

test "certificate message frames one or more DER blobs" {
    const gpa = std.testing.allocator;
    const first = [_]u8{ 0x30, 0x00 };
    const second = [_]u8{ 0xAA, 0xBB, 0xCC };
    const parts = [_][]const u8{ &first, &second };

    const body = try buildCertificateMessage(gpa, &parts);
    defer gpa.free(body);
    try std.testing.expectEqual(@as(usize, 3 + (3 + 2) + (3 + 3)), body.len);

    const certificates = try parseCertificateMessage(gpa, body);
    defer deinitCertificateMessage(gpa, certificates);
    try std.testing.expectEqual(@as(usize, 2), certificates.len);
    try std.testing.expectEqualSlices(u8, &first, certificates[0]);
    try std.testing.expectEqualSlices(u8, &second, certificates[1]);

    // A total length that disagrees with the body.
    try std.testing.expectError(error.InvalidLength, parseCertificateMessage(gpa, body[0..3]));

    // An entry length that runs past the end.
    const truncated = [_]u8{ 0, 0, 4, 0, 0, 9, 0x01 };
    try std.testing.expectError(error.Truncated, parseCertificateMessage(gpa, &truncated));
}

test "certificate verify signs the transcript hash" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const client_key = EcdsaKeyPair.generate(io);

    var transcript = Transcript.init();
    const hello = try buildHandshake(gpa, handshake_type.client_hello, 0, "client hello body");
    defer gpa.free(hello);
    const server = try buildHandshake(gpa, handshake_type.server_hello, 1, "server hello body");
    defer gpa.free(server);
    transcript.add(hello);
    transcript.add(server);
    const digest = transcript.digest();

    const body = try buildCertificateVerify(gpa, client_key, &digest);
    defer gpa.free(body);

    var verify = try parseCertificateVerify(gpa, body);
    defer verify.deinit(gpa);
    try std.testing.expectEqual(@as(u8, signature_scheme.hash_sha256), verify.hash_algorithm);
    try std.testing.expectEqual(@as(u8, signature_scheme.ecdsa), verify.signature_algorithm);
    try std.testing.expect(verifyCertificateVerify(&verify, client_key.public_key, &digest));

    var other_digest = digest;
    other_digest[0] ^= 0x01;
    try std.testing.expect(!verifyCertificateVerify(&verify, client_key.public_key, &other_digest));

    const other_key = EcdsaKeyPair.generate(io);
    try std.testing.expect(!verifyCertificateVerify(&verify, other_key.public_key, &digest));

    const tampered = try gpa.dupe(u8, body);
    defer gpa.free(tampered);
    tampered[body.len - 1] ^= 0x01;
    var tampered_verify = try parseCertificateVerify(gpa, tampered);
    defer tampered_verify.deinit(gpa);
    try std.testing.expect(!verifyCertificateVerify(&tampered_verify, client_key.public_key, &digest));
}

test "certificate verify rejects bad framing" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.Truncated, parseCertificateVerify(gpa, &[_]u8{ 4, 3 }));
    try std.testing.expectError(error.InvalidLength, parseCertificateVerify(gpa, &[_]u8{ 4, 3, 0, 5, 1 }));
}
