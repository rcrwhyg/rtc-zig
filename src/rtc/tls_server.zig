//! Minimal TLS 1.2 server for the TURN-over-TLS control connection.
//!
//! Scope: ECDHE_ECDSA_AES_128_GCM_SHA256 (0xC02B), X25519, P-256
//! ECDSA-SHA256 certificates, full handshake, record protection and
//! close_notify. Session resumption, renegotiation, client certificates,
//! ALPN, SNI policy and TLS 1.3 are intentionally outside this teaching
//! profile.

const std = @import("std");
const net = @import("../common/net.zig");
const dtls = @import("dtls.zig");
const x509 = @import("x509.zig");

const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const record_header_length = 5;
const max_plaintext = 1 << 14;
const max_ciphertext = max_plaintext + 2048;
const max_handshake = 0xFFFF;

const content_type = struct {
    const change_cipher_spec: u8 = 20;
    const alert: u8 = 21;
    const handshake: u8 = 22;
    const application_data: u8 = 23;
};

const handshake_type = struct {
    const client_hello: u8 = 1;
    const server_hello: u8 = 2;
    const certificate: u8 = 11;
    const server_key_exchange: u8 = 12;
    const server_hello_done: u8 = 14;
    const client_key_exchange: u8 = 16;
    const finished: u8 = 20;
};

pub const Config = struct {
    /// Leaf first, followed by any intermediates. DER encoded.
    certificate_chain: []const []const u8,
    key_pair: x509.EcdsaKeyPair,
};

const RawRecord = struct {
    content_type: u8,
    version: u16,
    fragment: []u8,

    fn deinit(self: *RawRecord, gpa: std.mem.Allocator) void {
        gpa.free(self.fragment);
        self.* = undefined;
    }
};

const ParsedClientHello = struct {
    random: [32]u8,
    renegotiation: bool,
    ec_point_formats: bool,
};

pub const Connection = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    client_key: [16]u8,
    server_key: [16]u8,
    client_iv: [4]u8,
    server_iv: [4]u8,
    read_sequence: u64,
    write_sequence: u64,
    closed: bool = false,

    /// Reads one decrypted application record. Returns null on close_notify.
    /// The caller owns the returned allocation.
    pub fn readApplication(self: *Connection, gpa: std.mem.Allocator) !?[]u8 {
        while (true) {
            var record = try readRecord(gpa, self.io, &self.stream);
            defer record.deinit(gpa);
            if (record.content_type != content_type.application_data and
                record.content_type != content_type.alert and
                record.content_type != content_type.handshake)
            {
                return error.TlsUnexpectedMessage;
            }
            if (self.read_sequence == std.math.maxInt(u64)) return error.SequenceOverflow;
            const plaintext = try decryptRecord(
                gpa,
                self.client_key,
                self.client_iv,
                self.read_sequence,
                record.content_type,
                record.version,
                record.fragment,
            );
            errdefer gpa.free(plaintext);
            self.read_sequence += 1;

            switch (record.content_type) {
                content_type.application_data => return plaintext,
                content_type.alert => {
                    defer gpa.free(plaintext);
                    if (plaintext.len != 2) return error.TlsUnexpectedMessage;
                    if (plaintext[0] == 1 and plaintext[1] == 0) return null;
                    return error.TlsAlert;
                },
                content_type.handshake => {
                    gpa.free(plaintext);
                    return error.TlsRenegotiationUnsupported;
                },
                else => unreachable,
            }
        }
    }

    /// Encrypts and sends one or more application records.
    pub fn writeApplication(self: *Connection, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const end = @min(offset + max_plaintext, bytes.len);
            if (self.write_sequence == std.math.maxInt(u64)) return error.SequenceOverflow;
            try encryptRecord(
                self.gpa,
                self.io,
                self.stream,
                self.server_key,
                self.server_iv,
                self.write_sequence,
                content_type.application_data,
                0x0303,
                bytes[offset..end],
            );
            self.write_sequence += 1;
            offset = end;
        }
        if (bytes.len == 0) {
            if (self.write_sequence == std.math.maxInt(u64)) return error.SequenceOverflow;
            try encryptRecord(
                self.gpa,
                self.io,
                self.stream,
                self.server_key,
                self.server_iv,
                self.write_sequence,
                content_type.application_data,
                0x0303,
                &.{},
            );
            self.write_sequence += 1;
        }
    }

    pub fn close(self: *Connection) void {
        if (self.closed) return;
        self.closed = true;
        if (self.write_sequence != std.math.maxInt(u64)) {
            const alert = [_]u8{ 1, 0 }; // warning, close_notify
            encryptRecord(
                self.gpa,
                self.io,
                self.stream,
                self.server_key,
                self.server_iv,
                self.write_sequence,
                content_type.alert,
                0x0303,
                &alert,
            ) catch {};
        }
        self.stream.close(self.io);
    }
};

/// Performs the TLS 1.2 server handshake over an already-connected stream.
/// On success, the returned `Connection` owns the stream.
pub fn accept(
    gpa: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    config: Config,
) !Connection {
    if (config.certificate_chain.len == 0) return error.MissingCertificate;
    const leaf = try x509.parse(config.certificate_chain[0]);
    const cert_public = leaf.public_key.toUncompressedSec1();
    const key_public = config.key_pair.public_key.toUncompressedSec1();
    if (!std.mem.eql(u8, &cert_public, &key_public)) return error.CertificateKeyMismatch;

    const client_hello_message = try readHandshakeMessage(gpa, io, &stream);
    defer gpa.free(client_hello_message);
    if (client_hello_message[0] != handshake_type.client_hello) return error.TlsUnexpectedMessage;
    const client_hello_body = client_hello_message[4..];
    const client_hello = try parseClientHello(client_hello_body);

    var server_random: [32]u8 = undefined;
    try io.randomSecure(&server_random);
    const server_hello_body = try buildServerHelloBody(
        gpa,
        &server_random,
        client_hello.renegotiation,
        client_hello.ec_point_formats,
    );
    defer gpa.free(server_hello_body);

    const ephemeral = dtls.ecdhe.generate(io);
    const ske_body = try dtls.buildSignedServerKeyExchange(
        gpa,
        config.key_pair,
        dtls.named_group.x25519,
        &ephemeral.public_key,
        &client_hello.random,
        &server_random,
    );
    defer gpa.free(ske_body);
    const certificate_body = try dtls.buildCertificateMessage(gpa, config.certificate_chain);
    defer gpa.free(certificate_body);

    var transcript = dtls.Transcript.init();
    transcript.add(client_hello_message);

    var flight: std.ArrayList(u8) = .empty;
    defer flight.deinit(gpa);
    try appendHandshakeMessage(gpa, &flight, handshake_type.server_hello, server_hello_body);
    try appendHandshakeMessage(gpa, &flight, handshake_type.certificate, certificate_body);
    try appendHandshakeMessage(gpa, &flight, handshake_type.server_key_exchange, ske_body);
    try appendHandshakeMessage(gpa, &flight, handshake_type.server_hello_done, &.{});
    transcript.add(flight.items);
    try sendPlainRecord(io, stream, content_type.handshake, 0x0303, flight.items);

    const client_key_exchange = try readHandshakeMessage(gpa, io, &stream);
    defer gpa.free(client_key_exchange);
    if (client_key_exchange[0] != handshake_type.client_key_exchange) {
        return error.TlsUnexpectedMessage;
    }
    const cke_body = client_key_exchange[4..];
    if (cke_body.len != 1 + dtls.ecdhe.key_length or cke_body[0] != dtls.ecdhe.key_length) {
        return error.TlsUnsupportedGroup;
    }
    var client_public: [32]u8 = undefined;
    @memcpy(&client_public, cke_body[1..]);
    const pre_master = try dtls.ecdhe.preMasterSecret(ephemeral.secret_key, client_public);
    transcript.add(client_key_exchange);

    const master = dtls.masterSecret(&pre_master, &client_hello.random, &server_random);
    const keys = dtls.keyBlock(&master, &client_hello.random, &server_random);

    var ccs = try readRecord(gpa, io, &stream);
    defer ccs.deinit(gpa);
    if (ccs.content_type != content_type.change_cipher_spec or
        ccs.fragment.len != 1 or ccs.fragment[0] != 1)
    {
        return error.TlsUnexpectedMessage;
    }

    var client_finished_record = try readRecord(gpa, io, &stream);
    defer client_finished_record.deinit(gpa);
    if (client_finished_record.content_type != content_type.handshake) {
        return error.TlsUnexpectedMessage;
    }
    const client_finished_plaintext = try decryptRecord(
        gpa,
        keys.client_write_key,
        keys.client_write_iv,
        0,
        client_finished_record.content_type,
        client_finished_record.version,
        client_finished_record.fragment,
    );
    defer gpa.free(client_finished_plaintext);
    if (client_finished_plaintext.len != 16 or
        client_finished_plaintext[0] != handshake_type.finished or
        readU24(client_finished_plaintext[1..4]) != 12)
    {
        return error.TlsUnexpectedMessage;
    }
    const transcript_hash = transcript.digest();
    const expected_client = dtls.finishedVerifyData(&master, "client finished", &transcript_hash);
    const provided_client = client_finished_plaintext[4..16].*;
    if (!std.crypto.timing_safe.eql([12]u8, expected_client, provided_client)) {
        return error.TlsVerifyFailed;
    }
    transcript.add(client_finished_plaintext);

    const server_hash = transcript.digest();
    const server_verify = dtls.finishedVerifyData(&master, "server finished", &server_hash);
    var server_finished: [16]u8 = undefined;
    server_finished[0] = handshake_type.finished;
    writeU24(server_finished[1..4], 12);
    @memcpy(server_finished[4..], &server_verify);
    try sendPlainRecord(io, stream, content_type.change_cipher_spec, 0x0303, &[_]u8{1});
    try encryptRecord(
        gpa,
        io,
        stream,
        keys.server_write_key,
        keys.server_write_iv,
        0,
        content_type.handshake,
        0x0303,
        &server_finished,
    );

    return .{
        .gpa = gpa,
        .io = io,
        .stream = stream,
        .client_key = keys.client_write_key,
        .server_key = keys.server_write_key,
        .client_iv = keys.client_write_iv,
        .server_iv = keys.server_write_iv,
        .read_sequence = 1,
        .write_sequence = 1,
    };
}

fn parseClientHello(body: []const u8) !ParsedClientHello {
    if (body.len < 2 + 32 + 1 + 2 + 1) return error.Truncated;
    const version = readU16(body[0..2]);
    if (version < 0x0301 or version > 0x0303) return error.TlsUnsupportedVersion;
    var random: [32]u8 = undefined;
    @memcpy(&random, body[2..34]);

    var index: usize = 34;
    const session_length = body[index];
    index += 1;
    if (session_length > 32 or index + session_length > body.len) return error.Truncated;
    index += session_length;

    if (index + 2 > body.len) return error.Truncated;
    const suites_length = readU16(body[index..][0..2]);
    index += 2;
    if (suites_length % 2 != 0 or index + suites_length > body.len) return error.InvalidLength;
    var cipher_ok = false;
    var scsv = false;
    var suite_index: usize = 0;
    while (suite_index < suites_length) : (suite_index += 2) {
        const suite = readU16(body[index + suite_index ..][0..2]);
        if (suite == dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256) cipher_ok = true;
        if (suite == 0x00FF) scsv = true;
    }
    if (!cipher_ok) return error.TlsUnsupportedCipher;
    index += suites_length;

    if (index + 1 > body.len) return error.Truncated;
    const compression_length = body[index];
    index += 1;
    if (index + compression_length > body.len) return error.Truncated;
    var null_compression = false;
    for (body[index..][0..compression_length]) |method| {
        if (method == 0) null_compression = true;
    }
    if (!null_compression) return error.TlsUnsupportedCompression;
    index += compression_length;

    var renegotiation = scsv;
    var ec_point_formats = false;
    var has_x25519 = false;
    var has_ecdsa_sha256 = false;
    if (index < body.len) {
        if (index + 2 > body.len) return error.Truncated;
        const extensions_length = readU16(body[index..][0..2]);
        index += 2;
        if (index + extensions_length != body.len) return error.InvalidLength;
        const end = index + extensions_length;
        while (index < end) {
            if (index + 4 > end) return error.Truncated;
            const kind = readU16(body[index..][0..2]);
            const length = readU16(body[index + 2 ..][0..2]);
            index += 4;
            if (index + length > end) return error.Truncated;
            const data = body[index..][0..length];
            switch (kind) {
                10 => has_x25519 = try containsU16List(data, dtls.named_group.x25519),
                11 => ec_point_formats = try containsU8List(data, 0),
                13 => has_ecdsa_sha256 = try containsU16List(data, 0x0403),
                0xFF01 => renegotiation = true,
                else => {},
            }
            index += length;
        }
    }
    if (!has_x25519) return error.TlsUnsupportedGroup;
    if (!has_ecdsa_sha256) return error.TlsUnsupportedSignature;
    return .{
        .random = random,
        .renegotiation = renegotiation,
        .ec_point_formats = ec_point_formats,
    };
}

fn containsU16List(data: []const u8, expected: u16) !bool {
    if (data.len < 2) return error.Truncated;
    const bytes = readU16(data[0..2]);
    if (bytes % 2 != 0 or 2 + bytes != data.len) return error.InvalidLength;
    var index: usize = 2;
    while (index < data.len) : (index += 2) {
        if (readU16(data[index..][0..2]) == expected) return true;
    }
    return false;
}

fn containsU8List(data: []const u8, expected: u8) !bool {
    if (data.len < 1) return error.Truncated;
    const bytes = data[0];
    if (1 + bytes != data.len) return error.InvalidLength;
    for (data[1..]) |value| {
        if (value == expected) return true;
    }
    return false;
}

fn buildServerHelloBody(
    gpa: std.mem.Allocator,
    server_random: *const [32]u8,
    renegotiation: bool,
    ec_point_formats: bool,
) ![]u8 {
    var extensions: std.ArrayList(u8) = .empty;
    defer extensions.deinit(gpa);
    if (renegotiation) {
        try extensions.appendSlice(gpa, &[_]u8{ 0xFF, 0x01, 0x00, 0x01, 0x00 });
    }
    if (ec_point_formats) {
        try extensions.appendSlice(gpa, &[_]u8{ 0x00, 0x0B, 0x00, 0x02, 0x01, 0x00 });
    }

    const extension_bytes: usize = if (extensions.items.len == 0) 0 else 2 + extensions.items.len;
    const body = try gpa.alloc(u8, 2 + 32 + 1 + 2 + 1 + extension_bytes);
    errdefer gpa.free(body);
    writeU16(body[0..2], 0x0303);
    @memcpy(body[2..34], server_random);
    body[34] = 0; // no session resumption
    writeU16(body[35..37], dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256);
    body[37] = 0;
    if (extensions.items.len > 0) {
        writeU16(body[38..40], @intCast(extensions.items.len));
        @memcpy(body[40..], extensions.items);
    }
    return body;
}

fn appendHandshakeMessage(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    kind: u8,
    body: []const u8,
) !void {
    if (body.len > max_handshake) return error.TooLarge;
    try list.append(gpa, kind);
    var length: [3]u8 = undefined;
    writeU24(&length, @intCast(body.len));
    try list.appendSlice(gpa, &length);
    try list.appendSlice(gpa, body);
}

fn readHandshakeMessage(gpa: std.mem.Allocator, io: std.Io, stream: *const net.Stream) ![]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(gpa);
    while (true) {
        var record = try readRecord(gpa, io, stream);
        defer record.deinit(gpa);
        if (record.content_type == content_type.alert) return error.TlsAlert;
        if (record.content_type != content_type.handshake) return error.TlsUnexpectedMessage;
        try buffer.appendSlice(gpa, record.fragment);
        if (buffer.items.len >= 4) {
            const length = readU24(buffer.items[1..4]);
            if (length > max_handshake) return error.TooLarge;
            const total = 4 + @as(usize, length);
            if (buffer.items.len == total) return buffer.toOwnedSlice(gpa);
            if (buffer.items.len > total) return error.TlsUnexpectedMessage;
        }
    }
}

fn readRecord(gpa: std.mem.Allocator, io: std.Io, stream: *const net.Stream) !RawRecord {
    var header: [record_header_length]u8 = undefined;
    try net.readExact(io, stream, &header);
    const length = readU16(header[3..5]);
    if (length > max_ciphertext) return error.TlsRecordOverflow;
    const fragment = try gpa.alloc(u8, length);
    errdefer gpa.free(fragment);
    try net.readExact(io, stream, fragment);
    return .{
        .content_type = header[0],
        .version = readU16(header[1..3]),
        .fragment = fragment,
    };
}

fn sendPlainRecord(
    io: std.Io,
    stream: net.Stream,
    kind: u8,
    version: u16,
    payload: []const u8,
) !void {
    if (payload.len > max_plaintext) return error.TlsRecordOverflow;
    var header: [record_header_length]u8 = undefined;
    header[0] = kind;
    writeU16(header[1..3], version);
    writeU16(header[3..5], @intCast(payload.len));
    try net.writeAll(io, stream, &header);
    try net.writeAll(io, stream, payload);
}

fn encryptRecord(
    gpa: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    key: [16]u8,
    iv: [4]u8,
    sequence: u64,
    kind: u8,
    version: u16,
    plaintext: []const u8,
) !void {
    if (plaintext.len > max_plaintext) return error.TlsRecordOverflow;
    var explicit: [8]u8 = undefined;
    std.mem.writeInt(u64, &explicit, sequence, .big);
    var nonce: [12]u8 = undefined;
    @memcpy(nonce[0..4], &iv);
    @memcpy(nonce[4..12], &explicit);
    var aad: [13]u8 = undefined;
    @memcpy(aad[0..8], &explicit);
    aad[8] = kind;
    writeU16(aad[9..11], version);
    writeU16(aad[11..13], @intCast(plaintext.len));

    const fragment_length = 8 + plaintext.len + 16;
    const record = try gpa.alloc(u8, record_header_length + fragment_length);
    defer gpa.free(record);
    record[0] = kind;
    writeU16(record[1..3], version);
    writeU16(record[3..5], @intCast(fragment_length));
    @memcpy(record[5..13], &explicit);

    var tag: [16]u8 = undefined;
    const ciphertext = record[13..][0..plaintext.len];
    Aes128Gcm.encrypt(ciphertext, &tag, plaintext, &aad, nonce, key);
    @memcpy(record[13 + plaintext.len ..][0..16], &tag);
    try net.writeAll(io, stream, record);
}

fn decryptRecord(
    gpa: std.mem.Allocator,
    key: [16]u8,
    iv: [4]u8,
    sequence: u64,
    kind: u8,
    version: u16,
    fragment: []const u8,
) ![]u8 {
    if (fragment.len < 8 + 16) return error.Truncated;
    const explicit = fragment[0..8];
    var expected: [8]u8 = undefined;
    std.mem.writeInt(u64, &expected, sequence, .big);
    if (!std.mem.eql(u8, explicit, &expected)) return error.TlsDecryptError;

    const ciphertext_length = fragment.len - 8 - 16;
    const ciphertext = fragment[8..][0..ciphertext_length];
    const tag = fragment[8 + ciphertext_length ..][0..16].*;
    var nonce: [12]u8 = undefined;
    @memcpy(nonce[0..4], &iv);
    @memcpy(nonce[4..12], explicit);
    var aad: [13]u8 = undefined;
    @memcpy(aad[0..8], &expected);
    aad[8] = kind;
    writeU16(aad[9..11], version);
    writeU16(aad[11..13], @intCast(ciphertext_length));

    const plaintext = try gpa.alloc(u8, ciphertext_length);
    errdefer gpa.free(plaintext);
    Aes128Gcm.decrypt(plaintext, ciphertext, tag, &aad, nonce, key) catch {
        return error.TlsDecryptError;
    };
    return plaintext;
}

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

test "TLS 1.2 server completes a TURN allocation handshake" {
    const turn = @import("turn.zig");
    const turn_server = @import("turn_server.zig");
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const key_pair = x509.EcdsaKeyPair.generate(io);
    const certificate = try x509.buildSelfSignedP256(
        gpa,
        key_pair,
        "localhost",
        &[_]u8{1},
        "250101000000Z",
        "350101000000Z",
    );
    defer gpa.free(certificate);
    const chain = [_][]const u8{certificate};

    const users = [_]turn.User{.{
        .username = "alice",
        .password = "secret",
        .max_allocations = 1,
    }};
    var server = turn_server.Server.initWithSecret(gpa, .{
        .realm = "example.org",
        .users = &users,
    }, @splat(0x5a));
    defer server.deinit();
    const nonce = server.currentNonce(0);
    const auth = turn.authForKey("alice", "example.org", nonce.slice(), "secret");

    var bind_address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try bind_address.listen(io, .{});
    defer listener.deinit(io);
    const listen_port = listener.socket.address.getPort();

    var from_address: [16]u8 = @splat(0);
    from_address[0..4].* = .{ 127, 0, 0, 1 };
    var relay_address: [16]u8 = @splat(0);
    relay_address[0..4].* = .{ 127, 0, 0, 1 };
    const from = @import("stun.zig").SocketAddress{
        .family = .ipv4,
        .port = 40000,
        .address = from_address,
    };
    const relay = @import("stun.zig").SocketAddress{
        .family = .ipv4,
        .port = 50000,
        .address = relay_address,
    };

    const ServerContext = struct {
        server: *turn_server.Server,
        io: std.Io,
        gpa: std.mem.Allocator,
        listener: *net.Server,
        chain: []const []const u8,
        key_pair: x509.EcdsaKeyPair,
        from: @import("stun.zig").SocketAddress,
        relay: @import("stun.zig").SocketAddress,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.serve() catch {
                self.failed.store(true, .release);
            };
        }

        fn serve(self: *@This()) !void {
            const stream = try self.listener.accept(self.io);
            var connection = try accept(self.gpa, self.io, stream, .{
                .certificate_chain = self.chain,
                .key_pair = self.key_pair,
            });
            defer connection.close();
            const request = (try connection.readApplication(self.gpa)) orelse return error.EndOfStream;
            defer self.gpa.free(request);
            var reply = try self.server.handle(request, self.from, 0, .{ .primary = self.relay });
            defer reply.deinit(self.gpa);
            try connection.writeApplication(reply.response.?);
        }
    };

    var context = ServerContext{
        .server = &server,
        .io = io,
        .gpa = gpa,
        .listener = &listener,
        .chain = &chain,
        .key_pair = key_pair,
        .from = from,
        .relay = relay,
    };
    const thread = try std.Thread.spawn(.{}, ServerContext.run, .{&context});

    const client_stream = try net.connect(io, "127.0.0.1", listen_port, 0);
    var client_owned = false;
    defer if (!client_owned) client_stream.close(io);
    var client = try testClientHandshake(gpa, io, client_stream);
    client_owned = true;
    defer client.deinit();
    const allocation_request = try turn.buildAllocateRequest(gpa, @splat(7), auth);
    defer gpa.free(allocation_request);
    try client.writeApplication(allocation_request);
    const allocation_response = (try client.readApplication()) orelse return error.EndOfStream;
    defer gpa.free(allocation_response);
    const allocation = try turn.parseAllocateResponse(gpa, allocation_response, auth.key[0..]);
    try std.testing.expectEqual(@as(u16, 50000), allocation.relayed.port);
    const close_notify = try client.readApplication();
    try std.testing.expect(close_notify == null);

    client.close();
    thread.join();
    try std.testing.expect(!context.failed.load(.acquire));
}

const TestClient = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    client_key: [16]u8,
    server_key: [16]u8,
    client_iv: [4]u8,
    server_iv: [4]u8,
    read_sequence: u64 = 1,
    write_sequence: u64 = 1,
    closed: bool = false,

    fn writeApplication(self: *TestClient, bytes: []const u8) !void {
        if (self.write_sequence == std.math.maxInt(u64)) return error.SequenceOverflow;
        try encryptRecord(
            self.gpa,
            self.io,
            self.stream,
            self.client_key,
            self.client_iv,
            self.write_sequence,
            content_type.application_data,
            0x0303,
            bytes,
        );
        self.write_sequence += 1;
    }

    fn readApplication(self: *TestClient) !?[]u8 {
        var record = try readRecord(self.gpa, self.io, &self.stream);
        defer record.deinit(self.gpa);
        if (self.read_sequence == std.math.maxInt(u64)) return error.SequenceOverflow;
        const plaintext = try decryptRecord(
            self.gpa,
            self.server_key,
            self.server_iv,
            self.read_sequence,
            record.content_type,
            record.version,
            record.fragment,
        );
        self.read_sequence += 1;
        if (record.content_type == content_type.alert) {
            self.gpa.free(plaintext);
            return null;
        }
        return plaintext;
    }

    fn close(self: *TestClient) void {
        if (self.closed) return;
        self.closed = true;
        self.stream.close(self.io);
    }

    fn deinit(self: *TestClient) void {
        self.close();
    }
};

fn testClientHandshake(gpa: std.mem.Allocator, io: std.Io, stream: net.Stream) !TestClient {
    var client_random: [32]u8 = @splat(0x11);
    try io.randomSecure(&client_random);
    const client_hello_body = try buildTestClientHelloBody(gpa, client_random);
    defer gpa.free(client_hello_body);
    var client_hello: std.ArrayList(u8) = .empty;
    defer client_hello.deinit(gpa);
    try appendHandshakeMessage(gpa, &client_hello, handshake_type.client_hello, client_hello_body);
    var transcript = dtls.Transcript.init();
    transcript.add(client_hello.items);
    try sendPlainRecord(io, stream, content_type.handshake, 0x0303, client_hello.items);

    var server_random: [32]u8 = undefined;
    var server_public: [32]u8 = undefined;
    var certificate_public: ?dtls.EcdsaPublicKey = null;
    {
        var record = try readRecord(gpa, io, &stream);
        defer record.deinit(gpa);
        if (record.content_type != content_type.handshake) return error.TlsUnexpectedMessage;
        var index: usize = 0;
        var saw_hello = false;
        var saw_certificate = false;
        var saw_ske = false;
        var saw_done = false;
        while (index < record.fragment.len) {
            if (index + 4 > record.fragment.len) return error.Truncated;
            const length = readU24(record.fragment[index + 1 ..][0..3]);
            const total = 4 + @as(usize, length);
            if (index + total > record.fragment.len) return error.Truncated;
            const message = record.fragment[index..][0..total];
            transcript.add(message);
            switch (message[0]) {
                handshake_type.server_hello => {
                    var hello = try dtls.parseServerHello(gpa, message[4..]);
                    defer hello.deinit(gpa);
                    if (hello.cipher_suite != dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256) {
                        return error.TlsUnsupportedCipher;
                    }
                    server_random = hello.random;
                    saw_hello = true;
                },
                handshake_type.certificate => {
                    const certificates = try dtls.parseCertificateMessage(gpa, message[4..]);
                    defer dtls.deinitCertificateMessage(gpa, certificates);
                    const server_certificate = try x509.parse(certificates[0]);
                    certificate_public = server_certificate.public_key;
                    saw_certificate = true;
                },
                handshake_type.server_key_exchange => {
                    var exchange = try dtls.parseServerKeyExchange(gpa, message[4..]);
                    defer exchange.deinit(gpa);
                    if (exchange.public_key.len != 32) return error.TlsUnsupportedGroup;
                    if (!saw_hello) return error.TlsUnexpectedMessage;
                    const public_key = certificate_public orelse return error.TlsUnexpectedMessage;
                    if (!dtls.verifyServerKeyExchange(
                        gpa,
                        &exchange,
                        public_key,
                        &client_random,
                        &server_random,
                    )) {
                        return error.TlsVerifyFailed;
                    }
                    @memcpy(&server_public, exchange.public_key);
                    saw_ske = true;
                },
                handshake_type.server_hello_done => saw_done = true,
                else => return error.TlsUnexpectedMessage,
            }
            index += total;
        }
        if (!saw_hello or !saw_certificate or !saw_ske or !saw_done) {
            return error.TlsUnexpectedMessage;
        }
    }

    const client_ephemeral = dtls.ecdhe.generate(io);
    var cke_body: [33]u8 = undefined;
    cke_body[0] = 32;
    @memcpy(cke_body[1..], &client_ephemeral.public_key);
    var client_key_exchange: std.ArrayList(u8) = .empty;
    defer client_key_exchange.deinit(gpa);
    try appendHandshakeMessage(gpa, &client_key_exchange, handshake_type.client_key_exchange, &cke_body);
    transcript.add(client_key_exchange.items);
    try sendPlainRecord(io, stream, content_type.handshake, 0x0303, client_key_exchange.items);
    try sendPlainRecord(io, stream, content_type.change_cipher_spec, 0x0303, &[_]u8{1});

    const pre_master = try dtls.ecdhe.preMasterSecret(client_ephemeral.secret_key, server_public);
    const master = dtls.masterSecret(&pre_master, &client_random, &server_random);
    const keys = dtls.keyBlock(&master, &client_random, &server_random);
    const client_hash = transcript.digest();
    const client_verify = dtls.finishedVerifyData(&master, "client finished", &client_hash);
    var client_finished: [16]u8 = undefined;
    client_finished[0] = handshake_type.finished;
    writeU24(client_finished[1..4], 12);
    @memcpy(client_finished[4..], &client_verify);
    transcript.add(&client_finished);
    try encryptRecord(
        gpa,
        io,
        stream,
        keys.client_write_key,
        keys.client_write_iv,
        0,
        content_type.handshake,
        0x0303,
        &client_finished,
    );

    var server_ccs = try readRecord(gpa, io, &stream);
    defer server_ccs.deinit(gpa);
    if (server_ccs.content_type != content_type.change_cipher_spec or
        server_ccs.fragment.len != 1 or server_ccs.fragment[0] != 1)
    {
        return error.TlsUnexpectedMessage;
    }
    var server_finished_record = try readRecord(gpa, io, &stream);
    defer server_finished_record.deinit(gpa);
    const server_finished = try decryptRecord(
        gpa,
        keys.server_write_key,
        keys.server_write_iv,
        0,
        server_finished_record.content_type,
        server_finished_record.version,
        server_finished_record.fragment,
    );
    defer gpa.free(server_finished);
    if (server_finished.len != 16 or server_finished[0] != handshake_type.finished or
        readU24(server_finished[1..4]) != 12)
    {
        return error.TlsUnexpectedMessage;
    }
    const server_hash = transcript.digest();
    const expected_server = dtls.finishedVerifyData(&master, "server finished", &server_hash);
    if (!std.crypto.timing_safe.eql([12]u8, expected_server, server_finished[4..16].*)) {
        return error.TlsVerifyFailed;
    }

    return .{
        .gpa = gpa,
        .io = io,
        .stream = stream,
        .client_key = keys.client_write_key,
        .server_key = keys.server_write_key,
        .client_iv = keys.client_write_iv,
        .server_iv = keys.server_write_iv,
    };
}

fn buildTestClientHelloBody(gpa: std.mem.Allocator, random: [32]u8) ![]u8 {
    var extensions: std.ArrayList(u8) = .empty;
    defer extensions.deinit(gpa);
    // supported_groups: x25519
    try extensions.appendSlice(gpa, &[_]u8{ 0x00, 0x0A, 0x00, 0x04, 0x00, 0x02, 0x00, 0x1D });
    // signature_algorithms: ecdsa_secp256r1_sha256
    try extensions.appendSlice(gpa, &[_]u8{ 0x00, 0x0D, 0x00, 0x04, 0x00, 0x02, 0x04, 0x03 });
    // ec_point_formats: uncompressed
    try extensions.appendSlice(gpa, &[_]u8{ 0x00, 0x0B, 0x00, 0x02, 0x01, 0x00 });
    // renegotiation_info: empty
    try extensions.appendSlice(gpa, &[_]u8{ 0xFF, 0x01, 0x00, 0x01, 0x00 });

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, &[_]u8{ 0x03, 0x03 });
    try body.appendSlice(gpa, &random);
    try body.append(gpa, 0); // empty session id
    try body.appendSlice(gpa, &[_]u8{ 0x00, 0x02, 0xC0, 0x2B });
    try body.appendSlice(gpa, &[_]u8{ 0x01, 0x00 });
    var ext_length: [2]u8 = undefined;
    writeU16(&ext_length, @intCast(extensions.items.len));
    try body.appendSlice(gpa, &ext_length);
    try body.appendSlice(gpa, extensions.items);
    return body.toOwnedSlice(gpa);
}

test "TLS client hello requires the supported cipher, group and signature" {
    const gpa = std.testing.allocator;
    const random: [32]u8 = @splat(0x11);

    {
        const body = try buildTestClientHelloBody(gpa, random);
        defer gpa.free(body);
        body[38] = 0x2A;
        try std.testing.expectError(error.TlsUnsupportedCipher, parseClientHello(body));
    }
    {
        const body = try buildTestClientHelloBody(gpa, random);
        defer gpa.free(body);
        body[50] = 0x1C;
        try std.testing.expectError(error.TlsUnsupportedGroup, parseClientHello(body));
    }
    {
        const body = try buildTestClientHelloBody(gpa, random);
        defer gpa.free(body);
        body[58] = 0x02;
        try std.testing.expectError(error.TlsUnsupportedSignature, parseClientHello(body));
    }
}
