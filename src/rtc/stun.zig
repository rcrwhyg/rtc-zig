//! STUN message encoding and decoding (RFC 5389).
//!
//! The parser covers the header, generic attributes, MAPPED-ADDRESS and
//! XOR-MAPPED-ADDRESS. TURN methods use the same header and attribute format;
//! only the method-specific attributes are missing.
//!
//! MESSAGE-INTEGRITY (HMAC-SHA1) and FINGERPRINT (CRC-32) are written and
//! verified by `buildWithOptions`, `verifyIntegrity` and `verifyFingerprint`.
//! `build` remains the plain, unauthenticated variant used by early lessons.

const std = @import("std");
const HmacSha1 = std.crypto.auth.hmac.HmacSha1;
const Crc32 = std.hash.Crc32;
const Md5 = std.crypto.hash.Md5;

pub const magic_cookie: u32 = 0x2112_A442;

pub const Error = error{
    Truncated,
    InvalidHeader,
    InvalidMagicCookie,
    InvalidAttribute,
    InvalidAddress,
    IntegrityMismatch,
    TooLarge,
} || std.mem.Allocator.Error;

pub const Class = enum(u2) {
    request = 0,
    indication = 1,
    success_response = 2,
    error_response = 3,
};

pub const Attribute = struct {
    kind: u16,
    /// Borrowed from the input buffer.
    value: []const u8,
};

pub const Message = struct {
    method: u16,
    class: Class,
    transaction_id: [12]u8,
    attributes: []Attribute,

    pub fn deinit(self: *Message, gpa: std.mem.Allocator) void {
        gpa.free(self.attributes);
        self.* = undefined;
    }

    pub fn attribute(self: *const Message, kind: u16) ?[]const u8 {
        for (self.attributes) |attr| {
            if (attr.kind == kind) return attr.value;
        }
        return null;
    }
};

pub const AttributeInput = struct {
    kind: u16,
    value: []const u8,
};

pub const Family = enum(u8) {
    ipv4 = 0x01,
    ipv6 = 0x02,
};

pub const SocketAddress = struct {
    family: Family,
    port: u16,
    /// IPv4 uses the first four bytes; IPv6 uses all sixteen.
    address: [16]u8,
};

pub const attribute_kind = struct {
    pub const mapped_address: u16 = 0x0001;
    pub const username: u16 = 0x0006;
    pub const message_integrity: u16 = 0x0008;
    pub const error_code: u16 = 0x0009;
    pub const realm: u16 = 0x0014;
    pub const nonce: u16 = 0x0015;
    pub const xor_mapped_address: u16 = 0x0020;
    pub const priority: u16 = 0x0024;
    pub const use_candidate: u16 = 0x0025;
    pub const software: u16 = 0x8022;
    pub const fingerprint: u16 = 0x8028;
    pub const ice_controlled: u16 = 0x8029;
    pub const ice_controlling: u16 = 0x802A;
};

pub const method = struct {
    pub const binding: u16 = 0x001;
    pub const allocate: u16 = 0x003;
    pub const refresh: u16 = 0x004;
    pub const send: u16 = 0x006;
    pub const data: u16 = 0x007;
    pub const create_permission: u16 = 0x008;
    pub const channel_bind: u16 = 0x009;
    /// RFC 6062 (TURN over TCP).
    pub const connect: u16 = 0x00A;
    pub const connection_bind: u16 = 0x00B;
    pub const connection_attempt: u16 = 0x00C;
};

fn paddedLength(length: usize) usize {
    return (length + 3) & ~@as(usize, 3);
}

fn readU16(data: []const u8, offset: usize) Error!u16 {
    if (offset + 2 > data.len) return error.Truncated;
    return std.mem.readInt(u16, data[offset..][0..2], .big);
}

fn readU32(data: []const u8, offset: usize) Error!u32 {
    if (offset + 4 > data.len) return error.Truncated;
    return std.mem.readInt(u32, data[offset..][0..4], .big);
}

fn encodeType(raw_method: u16, class: Class) u16 {
    const class_bits: u16 = @backingInt(class);
    return (raw_method & 0x000F) |
        ((raw_method & 0x0070) << 1) |
        ((raw_method & 0x0F80) << 2) |
        ((class_bits & 0x1) << 4) |
        ((class_bits & 0x2) << 7);
}

fn decodeMethod(message_type: u16) u16 {
    return (message_type & 0x000F) |
        ((message_type & 0x00E0) >> 1) |
        ((message_type & 0x3E00) >> 2);
}

fn decodeClass(message_type: u16) Class {
    const bits: u2 = @intCast(((message_type >> 4) & 0x1) | ((message_type >> 7) & 0x2));
    return @fromBackingInt(@intCast(bits));
}

pub const integrity_length: usize = 20;
pub const fingerprint_length: usize = 8;
pub const fingerprint_xor: u32 = 0x5354_554E;

pub const BuildOptions = struct {
    /// HMAC-SHA1 key for MESSAGE-INTEGRITY. Null omits the attribute.
    integrity_key: ?[]const u8 = null,
    /// Appends FINGERPRINT as the final attribute.
    fingerprint: bool = false,
};

/// Builds a complete STUN message. Attribute values are padded to four bytes.
pub fn build(
    gpa: std.mem.Allocator,
    raw_method: u16,
    class: Class,
    transaction_id: [12]u8,
    attributes: []const AttributeInput,
) Error![]u8 {
    return buildWithOptions(gpa, raw_method, class, transaction_id, attributes, .{});
}

/// Builds a message with optional MESSAGE-INTEGRITY and FINGERPRINT. Both
/// attributes are appended by this function; callers must not include them in
/// `attributes` themselves.
pub fn buildWithOptions(
    gpa: std.mem.Allocator,
    raw_method: u16,
    class: Class,
    transaction_id: [12]u8,
    attributes: []const AttributeInput,
    options: BuildOptions,
) Error![]u8 {
    var body_length: usize = 0;
    for (attributes) |attr| {
        if (attr.kind == attribute_kind.message_integrity or attr.kind == attribute_kind.fingerprint) {
            return error.InvalidAttribute;
        }
        body_length += 4 + paddedLength(attr.value.len);
    }

    const integrity_size: usize = if (options.integrity_key != null) 4 + integrity_length else 0;
    const fingerprint_size: usize = if (options.fingerprint) fingerprint_length else 0;
    const total_body = body_length + integrity_size + fingerprint_size;
    if (total_body > 0xFFFF) return error.TooLarge;

    const message = try gpa.alloc(u8, 20 + total_body);
    errdefer gpa.free(message);

    std.mem.writeInt(u16, message[0..2], encodeType(raw_method, class), .big);
    std.mem.writeInt(u32, message[4..8], magic_cookie, .big);
    @memcpy(message[8..20], &transaction_id);

    var offset: usize = 20;
    for (attributes) |attr| {
        std.mem.writeInt(u16, message[offset..][0..2], attr.kind, .big);
        std.mem.writeInt(u16, message[offset + 2 ..][0..2], @intCast(attr.value.len), .big);
        @memcpy(message[offset + 4 ..][0..attr.value.len], attr.value);

        const padding = paddedLength(attr.value.len) - attr.value.len;
        @memset(message[offset + 4 + attr.value.len ..][0..padding], 0);
        offset += 4 + paddedLength(attr.value.len);
    }

    if (options.integrity_key) |key| {
        const integrity_offset = offset;
        std.mem.writeInt(u16, message[integrity_offset..][0..2], attribute_kind.message_integrity, .big);
        std.mem.writeInt(u16, message[integrity_offset + 2 ..][0..2], integrity_length, .big);
        @memset(message[integrity_offset + 4 ..][0..integrity_length], 0);
        offset += 4 + integrity_length;

        // The header length covers MESSAGE-INTEGRITY but not FINGERPRINT, and
        // the HMAC input stops before the MESSAGE-INTEGRITY attribute itself.
        std.mem.writeInt(u16, message[2..4], @intCast(offset - 20), .big);
        var digest: [integrity_length]u8 = undefined;
        HmacSha1.create(&digest, message[0..integrity_offset], key);
        @memcpy(message[integrity_offset + 4 ..][0..integrity_length], &digest);
    }

    if (options.fingerprint) {
        const fingerprint_offset = offset;
        std.mem.writeInt(u16, message[fingerprint_offset..][0..2], attribute_kind.fingerprint, .big);
        std.mem.writeInt(u16, message[fingerprint_offset + 2 ..][0..2], 4, .big);
        offset += fingerprint_length;

        std.mem.writeInt(u16, message[2..4], @intCast(offset - 20), .big);
        const crc = Crc32.hash(message[0..fingerprint_offset]) ^ fingerprint_xor;
        std.mem.writeInt(u32, message[fingerprint_offset + 4 ..][0..4], crc, .big);
    }

    std.mem.writeInt(u16, message[2..4], @intCast(total_body), .big);
    return message;
}

/// Long-term credential key: MD5(username ":" realm ":" password).
pub fn longTermKey(username: []const u8, realm: []const u8, password: []const u8) [16]u8 {
    var hasher = Md5.init(.{});
    hasher.update(username);
    hasher.update(":");
    hasher.update(realm);
    hasher.update(":");
    hasher.update(password);
    var out: [16]u8 = undefined;
    hasher.final(&out);
    return out;
}

const FoundAttribute = struct {
    value: []const u8,
    start: usize,
    end: usize,
};

fn findAttribute(data: []const u8, kind: u16) ?FoundAttribute {
    if (data.len < 20) return null;
    const body_length = std.mem.readInt(u16, data[2..4], .big);
    const end = 20 + @as(usize, body_length);
    if (end > data.len) return null;

    var offset: usize = 20;
    while (offset + 4 <= end) {
        const attribute_type = std.mem.readInt(u16, data[offset..][0..2], .big);
        const value_length = std.mem.readInt(u16, data[offset + 2 ..][0..2], .big);
        const padded = paddedLength(value_length);
        if (offset + 4 + padded > end) return null;
        if (attribute_type == kind) {
            return .{
                .value = data[offset + 4 ..][0..value_length],
                .start = offset,
                .end = offset + 4 + value_length,
            };
        }
        offset += 4 + padded;
    }
    return null;
}

/// Verifies MESSAGE-INTEGRITY with `key` (the short-term password or the
/// long-term MD5 key). The header length is adjusted to end at the attribute,
/// as RFC 5389 section 15.4 requires.
pub fn verifyIntegrity(data: []const u8, key: []const u8) bool {
    const found = findAttribute(data, attribute_kind.message_integrity) orelse return false;
    if (found.value.len != integrity_length) return false;

    var header: [20]u8 = undefined;
    @memcpy(&header, data[0..20]);
    std.mem.writeInt(u16, header[2..4], @intCast(found.end - 20), .big);

    var ctx = HmacSha1.init(key);
    ctx.update(&header);
    ctx.update(data[20..found.start]);
    var digest: [integrity_length]u8 = undefined;
    ctx.final(&digest);

    return std.crypto.timing_safe.eql([integrity_length]u8, digest, found.value[0..integrity_length].*);
}

/// Verifies FINGERPRINT. It must be the last attribute in the message.
pub fn verifyFingerprint(data: []const u8) bool {
    const found = findAttribute(data, attribute_kind.fingerprint) orelse return false;
    if (found.value.len != 4) return false;
    if (found.end != 20 + @as(usize, std.mem.readInt(u16, data[2..4], .big))) return false;

    var header: [20]u8 = undefined;
    @memcpy(&header, data[0..20]);
    std.mem.writeInt(u16, header[2..4], @intCast(found.end - 20), .big);

    var crc = Crc32.init();
    crc.update(&header);
    crc.update(data[20..found.start]);
    const expected = crc.final() ^ fingerprint_xor;
    return expected == std.mem.readInt(u32, found.value[0..4], .big);
}

pub fn parse(gpa: std.mem.Allocator, data: []const u8) Error!Message {
    if (data.len < 20) return error.Truncated;

    const message_type = try readU16(data, 0);
    const body_length = try readU16(data, 2);
    const cookie = try readU32(data, 4);
    if (cookie != magic_cookie) return error.InvalidMagicCookie;
    if (body_length % 4 != 0) return error.InvalidHeader;

    const end = 20 + @as(usize, body_length);
    if (end > data.len) return error.Truncated;

    var attributes: std.ArrayList(Attribute) = .empty;
    errdefer attributes.deinit(gpa);

    var offset: usize = 20;
    while (offset < end) {
        if (offset + 4 > end) return error.InvalidAttribute;
        const kind = try readU16(data, offset);
        const value_length = try readU16(data, offset + 2);
        const padded = paddedLength(value_length);
        if (offset + 4 + padded > end) return error.InvalidAttribute;

        try attributes.append(gpa, .{
            .kind = kind,
            .value = data[offset + 4 ..][0..value_length],
        });
        offset += 4 + padded;
    }

    return .{
        .method = decodeMethod(message_type),
        .class = decodeClass(message_type),
        .transaction_id = data[8..20].*,
        .attributes = try attributes.toOwnedSlice(gpa),
    };
}

/// Decodes MAPPED-ADDRESS (0x0001) or XOR-MAPPED-ADDRESS (0x0020).
pub fn parseAddress(value: []const u8, transaction_id: [12]u8, xor: bool) Error!SocketAddress {
    if (value.len < 4) return error.InvalidAddress;
    const family: Family = switch (value[1]) {
        0x01 => .ipv4,
        0x02 => .ipv6,
        else => return error.InvalidAddress,
    };

    var port = try readU16(value, 2);
    var address: [16]u8 = @splat(0);

    switch (family) {
        .ipv4 => {
            if (value.len < 8) return error.InvalidAddress;
            @memcpy(address[0..4], value[4..8]);
            if (xor) {
                const cookie_bytes = [4]u8{ 0x21, 0x12, 0xA4, 0x42 };
                for (0..4) |i| address[i] ^= cookie_bytes[i];
            }
        },
        .ipv6 => {
            if (value.len < 20) return error.InvalidAddress;
            @memcpy(address[0..16], value[4..20]);
            if (xor) {
                const cookie_bytes = [4]u8{ 0x21, 0x12, 0xA4, 0x42 };
                for (0..4) |i| address[i] ^= cookie_bytes[i];
                for (0..12) |i| address[4 + i] ^= transaction_id[i];
            }
        },
    }

    if (xor) port ^= @truncate(magic_cookie >> 16);
    return .{ .family = family, .port = port, .address = address };
}

/// Writes the value part of a MAPPED-ADDRESS / XOR-MAPPED-ADDRESS attribute.
/// `buffer` must hold at least 20 bytes; the returned slice is 8 or 20 bytes.
pub fn writeAddressValue(
    address: SocketAddress,
    transaction_id: [12]u8,
    xor: bool,
    buffer: *[20]u8,
) []const u8 {
    buffer[0] = 0;
    buffer[1] = @backingInt(address.family);

    var port = address.port;
    if (xor) port ^= @truncate(magic_cookie >> 16);
    std.mem.writeInt(u16, buffer[2..4], port, .big);

    const length: usize = switch (address.family) {
        .ipv4 => 8,
        .ipv6 => 20,
    };

    const address_length: usize = switch (address.family) {
        .ipv4 => 4,
        .ipv6 => 16,
    };
    @memcpy(buffer[4..][0..address_length], address.address[0..address_length]);

    if (xor) {
        const cookie_bytes = [4]u8{ 0x21, 0x12, 0xA4, 0x42 };
        for (0..4) |i| buffer[4 + i] ^= cookie_bytes[i];
        if (address.family == .ipv6) {
            for (0..12) |i| buffer[4 + 4 + i] ^= transaction_id[i];
        }
    }

    return buffer[0..length];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_transaction = [12]u8{
    0x01, 0x23, 0x45, 0x67, 0x89, 0xab,
    0xcd, 0xef, 0x10, 0x32, 0x54, 0x76,
};

test "builds and parses a binding request" {
    const gpa = std.testing.allocator;
    const username = "alice";
    const priority = [4]u8{ 0x00, 0x00, 0x00, 0x1e };
    const attributes = [_]AttributeInput{
        .{ .kind = attribute_kind.username, .value = username },
        .{ .kind = attribute_kind.priority, .value = &priority },
    };

    const message = try build(gpa, method.binding, .request, test_transaction, &attributes);
    defer gpa.free(message);

    try std.testing.expectEqual(@as(u8, 0x00), message[0]);
    try std.testing.expectEqual(@as(u8, 0x01), message[1]);
    try std.testing.expectEqual(@as(u16, 20), std.mem.readInt(u16, message[2..4], .big));
    try std.testing.expectEqual(magic_cookie, std.mem.readInt(u32, message[4..8], .big));

    var parsed = try parse(gpa, message);
    defer parsed.deinit(gpa);

    try std.testing.expectEqual(method.binding, parsed.method);
    try std.testing.expectEqual(Class.request, parsed.class);
    try std.testing.expectEqualSlices(u8, &test_transaction, &parsed.transaction_id);
    try std.testing.expectEqualStrings(username, parsed.attribute(attribute_kind.username).?);
    try std.testing.expectEqualSlices(u8, &priority, parsed.attribute(attribute_kind.priority).?);
}

test "xor mapped address round trips IPv4 and IPv6" {
    const gpa = std.testing.allocator;

    const ipv4 = SocketAddress{
        .family = .ipv4,
        .port = 54_321,
        .address = .{ 192, 0, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    };
    var value_buffer: [20]u8 = undefined;
    const ipv4_value = writeAddressValue(ipv4, test_transaction, true, &value_buffer);
    const decoded_ipv4 = try parseAddress(ipv4_value, test_transaction, true);
    try std.testing.expectEqual(ipv4, decoded_ipv4);

    // Build a complete success response and parse it as a caller would.
    const attributes = [_]AttributeInput{
        .{ .kind = attribute_kind.xor_mapped_address, .value = ipv4_value },
    };
    const response = try build(gpa, method.binding, .success_response, test_transaction, &attributes);
    defer gpa.free(response);

    var parsed = try parse(gpa, response);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(Class.success_response, parsed.class);

    const decoded = try parseAddress(
        parsed.attribute(attribute_kind.xor_mapped_address).?,
        parsed.transaction_id,
        true,
    );
    try std.testing.expectEqual(ipv4, decoded);

    const ipv6 = SocketAddress{
        .family = .ipv6,
        .port = 443,
        .address = .{
            0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0,
            0,    0,    0,    0,    0, 0, 0, 1,
        },
    };
    const ipv6_value = writeAddressValue(ipv6, test_transaction, true, &value_buffer);
    const decoded_ipv6 = try parseAddress(ipv6_value, test_transaction, true);
    try std.testing.expectEqual(ipv6, decoded_ipv6);
}

test "rejects a bad cookie and truncated attributes" {
    const gpa = std.testing.allocator;
    const attributes = [_]AttributeInput{
        .{ .kind = attribute_kind.software, .value = "zig" },
    };
    const message = try build(gpa, method.binding, .request, test_transaction, &attributes);
    defer gpa.free(message);

    const corrupted = try gpa.dupe(u8, message);
    defer gpa.free(corrupted);
    corrupted[4] ^= 0xFF;
    try std.testing.expectError(error.InvalidMagicCookie, parse(gpa, corrupted));

    try std.testing.expectError(error.Truncated, parse(gpa, message[0..10]));

    const truncated = try gpa.dupe(u8, message);
    defer gpa.free(truncated);
    std.mem.writeInt(u16, truncated[2..4], 64, .big);
    try std.testing.expectError(error.Truncated, parse(gpa, truncated));
}

test "message integrity and fingerprint match the Python vector" {
    const gpa = std.testing.allocator;
    const username = "alice";
    const priority = [4]u8{ 0x00, 0x00, 0x00, 0x1e };
    const attributes = [_]AttributeInput{
        .{ .kind = attribute_kind.username, .value = username },
        .{ .kind = attribute_kind.priority, .value = &priority },
    };
    const message = try buildWithOptions(gpa, method.binding, .request, test_transaction, &attributes, .{
        .integrity_key = "secret",
        .fingerprint = true,
    });
    defer gpa.free(message);

    var buffer: [128]u8 = undefined;
    const expected_hex = "000100342112a4420123456789abcdef10325476" ++
        "00060005616c69636500000000" ++
        "2400040000001e" ++
        "00080014823f4145cad28d321c9fb978bab798b7c47b01c9" ++
        "8028000449b37f92";
    const expected = try std.fmt.hexToBytes(buffer[0 .. expected_hex.len / 2], expected_hex);
    try std.testing.expectEqualSlices(u8, expected, message);

    try std.testing.expect(verifyIntegrity(message, "secret"));
    try std.testing.expect(!verifyIntegrity(message, "wrong"));
    try std.testing.expect(verifyFingerprint(message));

    const tampered = try gpa.dupe(u8, message);
    defer gpa.free(tampered);
    tampered[24] ^= 0x01;
    try std.testing.expect(!verifyIntegrity(tampered, "secret"));
    try std.testing.expect(!verifyFingerprint(tampered));
}

test "long-term key matches the RFC 5389 example" {
    var buffer: [16]u8 = undefined;
    const expected = try std.fmt.hexToBytes(&buffer, "8493fbc53ba582fb4c044c456bdc40eb");
    const key = longTermKey("user", "realm", "pass");
    try std.testing.expectEqualSlices(u8, expected, &key);
}

test "callers cannot supply integrity attributes themselves" {
    const gpa = std.testing.allocator;
    var zeros: [20]u8 = @splat(0);
    const attrs = [_]AttributeInput{
        .{ .kind = attribute_kind.message_integrity, .value = &zeros },
    };
    try std.testing.expectError(
        error.InvalidAttribute,
        buildWithOptions(gpa, method.binding, .request, test_transaction, &attrs, .{}),
    );
}

test "integrity and fingerprint error paths" {
    const gpa = std.testing.allocator;
    const attrs = [_]AttributeInput{
        .{ .kind = attribute_kind.software, .value = "zig" },
    };

    // A message without the attributes cannot claim either property.
    const plain = try build(gpa, method.binding, .request, test_transaction, &attrs);
    defer gpa.free(plain);
    try std.testing.expect(!verifyIntegrity(plain, "secret"));
    try std.testing.expect(!verifyFingerprint(plain));

    const signed = try buildWithOptions(gpa, method.binding, .request, test_transaction, &attrs, .{
        .integrity_key = "secret",
        .fingerprint = true,
    });
    defer gpa.free(signed);
    try std.testing.expect(verifyIntegrity(signed, "secret"));
    try std.testing.expect(verifyFingerprint(signed));

    // Trailing bytes outside the body are ignored by both checks.
    const padded = try gpa.alloc(u8, signed.len + 4);
    defer gpa.free(padded);
    @memcpy(padded[0..signed.len], signed);
    @memset(padded[signed.len..], 0);
    try std.testing.expect(verifyIntegrity(padded, "secret"));
    try std.testing.expect(verifyFingerprint(padded));

    // FINGERPRINT must be the final attribute. Append a real attribute inside
    // the body and lengthen the header; the CRC scope then no longer matches
    // the end of the message.
    const extended = try gpa.alloc(u8, signed.len + 8);
    defer gpa.free(extended);
    @memcpy(extended[0..signed.len], signed);
    std.mem.writeInt(u16, extended[signed.len..][0..2], attribute_kind.software, .big);
    std.mem.writeInt(u16, extended[signed.len + 2 ..][0..2], 4, .big);
    @memset(extended[signed.len + 4 ..], 0);
    const body_length = std.mem.readInt(u16, extended[2..4], .big);
    std.mem.writeInt(u16, extended[2..4], body_length + 8, .big);
    try std.testing.expect(!verifyFingerprint(extended));
}

test "address parsing rejects malformed values" {
    var value: [20]u8 = @splat(0);

    // Unknown family (only 0x01 and 0x02 are valid).
    value[1] = 0x03;
    try std.testing.expectError(error.InvalidAddress, parseAddress(&value, test_transaction, true));

    // IPv4 needs 8 bytes, IPv6 needs 20.
    value[1] = 0x01;
    try std.testing.expectError(error.InvalidAddress, parseAddress(value[0..6], test_transaction, false));
    value[1] = 0x02;
    try std.testing.expectError(error.InvalidAddress, parseAddress(value[0..8], test_transaction, false));

    // Too short for even the family and port.
    try std.testing.expectError(error.InvalidAddress, parseAddress(value[0..3], test_transaction, false));

    // A valid IPv4 value still round trips without XOR.
    var buffer: [20]u8 = undefined;
    const address = SocketAddress{
        .family = .ipv4,
        .port = 3478,
        .address = .{ 198, 51, 100, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    };
    const written = writeAddressValue(address, test_transaction, false, &buffer);
    const parsed = try parseAddress(written, test_transaction, false);
    try std.testing.expectEqual(@as(u16, 3478), parsed.port);
    try std.testing.expectEqualSlices(u8, address.address[0..4], parsed.address[0..4]);
}
