//! SRTP AES-CM/HMAC-SHA1 protection (RFC 3711) and DTLS-SRTP key export
//! (RFC 5764).
//!
//! Scope:
//!   - AES-128 counter mode with the SRTP IV: `(salt*2^16) XOR (SSRC*2^64)
//!     XOR (index*2^16)`, where `index = ROC*2^16 + SEQ`;
//!   - HMAC-SHA1 over the authenticated portion plus the ROC, truncated to
//!     80 or 32 bits;
//!   - SRTCP protection: E flag, 31-bit index, encryption from the ninth
//!     octet, tag over the whole packet including the index;
//!   - the AEAD_AES_128_GCM profile (RFC 7714) for SRTP and SRTCP, with the
//!     12-octet salt and 16-octet tag;
//!   - the RFC 3711 key derivation with labels 0x00/0x01/0x02 for SRTP and
//!     0x03/0x04/0x05 for SRTCP, including a non-zero key_derivation_rate
//!     (`KeySchedule` / `SrtcpKeySchedule` cache one derivation interval);
//!   - the RFC 5764 exporter `EXTRACTOR-dtls_srtp` for the client and server
//!     master keys plus salts, for both the AES-CM and AES-GCM profiles;
//!   - a 64-entry replay window and the ROC/sequence estimator from RFC 3711
//!     appendix A;
//!   - an optional Master Key Identifier (MKI) for the AES-CM profiles,
//!     carried between the protected packet and the authentication tag, and for
//!     the AEAD profiles, where RFC 7714 places it after the GCM tag;
//!     deliberately left unauthenticated in both cases (RFC 3711 section 3.1).
//!
//! Not implemented: AES-f8.

const std = @import("std");
const dtls = @import("dtls.zig");
const rtp = @import("rtp.zig");
const rtcp = @import("rtcp.zig");

const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const HmacSha1 = std.crypto.auth.hmac.HmacSha1;

pub const profile = struct {
    pub const aes128_cm_hmac_sha1_80: u16 = 0x0001;
    pub const aes128_cm_hmac_sha1_32: u16 = 0x0002;
    pub const aead_aes_128_gcm: u16 = 0x0007;
    pub const aead_aes_256_gcm: u16 = 0x0008;
};

pub const cipher_key_length = 16;
pub const salt_length = 14;
pub const auth_key_length = 20;
pub const auth_tag_length = 10;
pub const short_auth_tag_length = 4;

pub const Error = error{
    Truncated,
    InvalidPacket,
    InvalidTagLength,
    AuthenticationFailed,
    /// The received MKI does not match the one in the cryptographic context.
    MkiMismatch,
} || std.mem.Allocator.Error;

pub const MasterKeys = struct {
    key: [cipher_key_length]u8,
    salt: [salt_length]u8,
};

pub const SessionKeys = struct {
    cipher_key: [cipher_key_length]u8,
    salt: [salt_length]u8,
    auth_key: [auth_key_length]u8,
};

// ---------------------------------------------------------------------------
// Key derivation (RFC 3711 section 4.3)
// ---------------------------------------------------------------------------

/// `r = index DIV key_derivation_rate`, with `a DIV 0 = 0` (RFC 3711 4.3.1).
/// The rate only changes which session keys are derived; IVs always use the
/// full index.
pub fn rateIndex(kdr: u32, index: u48) u48 {
    if (kdr == 0) return 0;
    return index / @as(u48, kdr);
}

/// RFC 3711 section 3.2.1 allows 0 or a power of two up to 2^24.
pub fn isValidKdr(kdr: u32) bool {
    return kdr == 0 or (kdr <= (@as(u32, 1) << 24) and std.math.isPowerOfTwo(kdr));
}

/// `PRF_n(k_master, x)` with the AES-CM PRF: `IV = x * 2^16`, output truncated
/// to `out.len` bytes. `r` is `index DIV key_derivation_rate`.
fn deriveKey(out: []u8, master: MasterKeys, label: u8, r: u48) void {
    deriveKeyWith(Aes128, salt_length, out, master.key, &master.salt, label, r);
}

/// Generic RFC 3711 key derivation for an AES-CM PRF. `key_id = label || r` is
/// right-aligned with the master salt. RFC 7714 uses the same construction for
/// the 256-bit GCM profile, with the AES-256-CM PRF from RFC 6188.
fn deriveKeyFor(
    comptime Aes: type,
    comptime salt_len: usize,
    out: []u8,
    master_key: [Aes.key_bits / 8]u8,
    master_salt: *const [salt_len]u8,
    label: u8,
    r: u48,
) void {
    comptime {
        if (salt_len < 7 or salt_len > 14) {
            @compileError("SRTP master salt length must be between 7 and 14 bytes");
        }
    }
    const salt = master_salt[0..];

    var x: [14]u8 = @splat(0);
    @memcpy(x[0..salt.len], salt);

    var key_id: [7]u8 = undefined;
    key_id[0] = label;
    std.mem.writeInt(u48, key_id[1..7], r, .big);
    const offset = salt.len - 7;
    for (key_id, 0..) |byte, i| x[offset + i] ^= byte;

    // PRF input is x * 2^16, so the salt occupies the high bytes of the IV.
    var iv: [16]u8 = @splat(0);
    @memcpy(iv[0..salt.len], x[0..salt.len]);
    aesCmKeystreamFor(Aes, iv, master_key, out);
}

fn deriveKeyWith(
    comptime Aes: type,
    comptime salt_len: usize,
    out: []u8,
    master_key: [Aes.key_bits / 8]u8,
    master_salt: *const [salt_len]u8,
    label: u8,
    r: u48,
) void {
    deriveKeyFor(Aes, salt_len, out, master_key, master_salt, label, r);
}

/// Derives one label for an explicit rate index. Exposed for tests that check
/// the Node-generated vectors.
pub fn deriveKeyForIndex(out: []u8, master: MasterKeys, label: u8, kdr: u32, index: u48) void {
    deriveKey(out, master, label, rateIndex(kdr, index));
}

fn deriveSessionKeysAt(master: MasterKeys, r: u48) SessionKeys {
    var keys: SessionKeys = undefined;
    deriveKey(&keys.cipher_key, master, 0x00, r);
    deriveKey(&keys.auth_key, master, 0x01, r);
    deriveKey(&keys.salt, master, 0x02, r);
    return keys;
}

pub fn deriveSessionKeys(master: MasterKeys) SessionKeys {
    return deriveSessionKeysAt(master, 0);
}

/// Session keys for the derivation interval that contains `index`.
pub fn deriveSessionKeysForIndex(master: MasterKeys, kdr: u32, index: u48) SessionKeys {
    return deriveSessionKeysAt(master, rateIndex(kdr, index));
}

pub const SrtcpKeys = struct {
    cipher_key: [cipher_key_length]u8,
    salt: [salt_length]u8,
    auth_key: [auth_key_length]u8,
};

/// SRTCP uses separate labels (0x03/0x04/0x05) so its session keys never
/// repeat the SRTP ones (RFC 3711 section 4.3.2).
fn deriveSrtcpSessionKeysAt(master: MasterKeys, r: u48) SrtcpKeys {
    var keys: SrtcpKeys = undefined;
    deriveKey(&keys.cipher_key, master, 0x03, r);
    deriveKey(&keys.auth_key, master, 0x04, r);
    deriveKey(&keys.salt, master, 0x05, r);
    return keys;
}

pub fn deriveSrtcpSessionKeys(master: MasterKeys) SrtcpKeys {
    return deriveSrtcpSessionKeysAt(master, 0);
}

pub fn deriveSrtcpSessionKeysForIndex(master: MasterKeys, kdr: u32, index: u48) SrtcpKeys {
    return deriveSrtcpSessionKeysAt(master, rateIndex(kdr, index));
}

/// Caches the session keys for the current derivation interval and the one
/// before it, so reordering across a rate boundary does not force a new
/// derivation. Call `keysFor` with the packet index and pass the result as
/// `Context.keys`; with `kdr = 0` the keys are derived once and never change.
///
/// A caller that also maintains an `IndexEstimator` can derive before
/// authentication exactly as RFC 3711 section 3.3 step 3 requires.
pub const KeySchedule = struct {
    master: MasterKeys,
    /// 0 or a power of two; see `isValidKdr`.
    kdr: u32 = 0,
    active_r: ?u48 = null,
    active_keys: SessionKeys = undefined,
    previous_r: ?u48 = null,
    previous_keys: SessionKeys = undefined,
    /// Derivations performed so far, for lessons and regression tests.
    derivations: usize = 0,

    pub fn keysFor(self: *KeySchedule, index: u48) SessionKeys {
        const r = rateIndex(self.kdr, index);
        if (self.active_r != null and self.active_r.? == r) return self.active_keys;
        if (self.previous_r != null and self.previous_r.? == r) return self.previous_keys;

        if (self.active_r) |current_r| {
            self.previous_r = current_r;
            self.previous_keys = self.active_keys;
        }
        self.active_r = r;
        self.active_keys = deriveSessionKeysAt(self.master, r);
        self.derivations += 1;
        return self.active_keys;
    }
};

pub const SrtcpKeySchedule = struct {
    master: MasterKeys,
    kdr: u32 = 0,
    active_r: ?u48 = null,
    active_keys: SrtcpKeys = undefined,
    previous_r: ?u48 = null,
    previous_keys: SrtcpKeys = undefined,
    derivations: usize = 0,

    pub fn keysFor(self: *SrtcpKeySchedule, index: u48) SrtcpKeys {
        const r = rateIndex(self.kdr, index);
        if (self.active_r != null and self.active_r.? == r) return self.active_keys;
        if (self.previous_r != null and self.previous_r.? == r) return self.previous_keys;

        if (self.active_r) |current_r| {
            self.previous_r = current_r;
            self.previous_keys = self.active_keys;
        }
        self.active_r = r;
        self.active_keys = deriveSrtcpSessionKeysAt(self.master, r);
        self.derivations += 1;
        return self.active_keys;
    }
};

// ---------------------------------------------------------------------------
// AES-GCM profile (RFC 7714)
// ---------------------------------------------------------------------------

pub const gcm_key_length = 16;
pub const gcm_key_length_256 = 32;
pub const gcm_salt_length = 12;
pub const gcm_tag_length = 16;

pub fn GcmKeys(comptime key_len: usize) type {
    return struct {
        key: [key_len]u8,
        salt: [gcm_salt_length]u8,
    };
}

pub const GcmMasterKeys = GcmKeys(gcm_key_length);

pub const GcmSessionKeys = GcmKeys(gcm_key_length);

/// The GCM profile has no separate authentication key, so only labels 0x00
/// and 0x02 are derived (RFC 7714 section 11).
fn deriveGcmSessionKeysAt(master: GcmMasterKeys, r: u48) GcmSessionKeys {
    var keys: GcmSessionKeys = undefined;
    deriveKeyWith(Aes128, gcm_salt_length, &keys.key, master.key, &master.salt, 0x00, r);
    deriveKeyWith(Aes128, gcm_salt_length, &keys.salt, master.key, &master.salt, 0x02, r);
    return keys;
}

pub fn deriveGcmSessionKeys(master: GcmMasterKeys) GcmSessionKeys {
    return deriveGcmSessionKeysAt(master, 0);
}

pub fn deriveGcmSessionKeysForIndex(master: GcmMasterKeys, kdr: u32, index: u48) GcmSessionKeys {
    return deriveGcmSessionKeysAt(master, rateIndex(kdr, index));
}

/// SRTCP keeps the RFC 3711 labels 0x03/0x05, so its encryption key and salt
/// never repeat the SRTP ones.
fn deriveGcmSrtcpSessionKeysAt(master: GcmMasterKeys, r: u48) GcmSessionKeys {
    var keys: GcmSessionKeys = undefined;
    deriveKeyWith(Aes128, gcm_salt_length, &keys.key, master.key, &master.salt, 0x03, r);
    deriveKeyWith(Aes128, gcm_salt_length, &keys.salt, master.key, &master.salt, 0x05, r);
    return keys;
}

pub fn deriveGcmSrtcpSessionKeys(master: GcmMasterKeys) GcmSessionKeys {
    return deriveGcmSrtcpSessionKeysAt(master, 0);
}

pub fn deriveGcmSrtcpSessionKeysForIndex(master: GcmMasterKeys, kdr: u32, index: u48) GcmSessionKeys {
    return deriveGcmSrtcpSessionKeysAt(master, rateIndex(kdr, index));
}

/// Derives one GCM label (0x00/0x02 for SRTP, 0x03/0x05 for SRTCP) at an
/// explicit rate index. Used by the Node vector test.
pub fn deriveGcmKeyForIndex(
    comptime key_len: usize,
    out: []u8,
    master: GcmKeys(key_len),
    label: u8,
    kdr: u32,
    index: u48,
) void {
    const Aes = if (key_len == gcm_key_length_256) Aes256 else Aes128;
    deriveKeyFor(Aes, gcm_salt_length, out, master.key, &master.salt, label, rateIndex(kdr, index));
}

pub const ExportedGcmKeys = struct {
    client: GcmMasterKeys,
    server: GcmMasterKeys,
};

/// DTLS-SRTP export for the GCM profile: 2*(16+12) = 56 bytes in the order
/// client key, server key, client salt, server salt.
pub fn exportGcmMasterKeys(
    master_secret: []const u8,
    client_random: *const [32]u8,
    server_random: *const [32]u8,
) ExportedGcmKeys {
    var seed: [64]u8 = undefined;
    @memcpy(seed[0..32], client_random);
    @memcpy(seed[32..64], server_random);

    var material: [2 * (gcm_key_length + gcm_salt_length)]u8 = undefined;
    dtls.prf(&material, master_secret, "EXTRACTOR-dtls_srtp", &seed);

    var keys: ExportedGcmKeys = undefined;
    @memcpy(&keys.client.key, material[0..gcm_key_length]);
    @memcpy(&keys.server.key, material[gcm_key_length..][0..gcm_key_length]);
    @memcpy(&keys.client.salt, material[2 * gcm_key_length ..][0..gcm_salt_length]);
    @memcpy(&keys.server.salt, material[2 * gcm_key_length + gcm_salt_length ..][0..gcm_salt_length]);
    return keys;
}

// --- AES-256-GCM (RFC 7714 section 12, RFC 6188 KDF) ---------------------

pub const GcmMasterKeys256 = GcmKeys(gcm_key_length_256);

pub const GcmSessionKeys256 = GcmKeys(gcm_key_length_256);

pub fn deriveGcm256SessionKeys(master: GcmMasterKeys256) GcmSessionKeys256 {
    return deriveGcm256SessionKeysAt(master, 0);
}

pub fn deriveGcm256SessionKeysForIndex(master: GcmMasterKeys256, kdr: u32, index: u48) GcmSessionKeys256 {
    return deriveGcm256SessionKeysAt(master, rateIndex(kdr, index));
}

fn deriveGcm256SessionKeysAt(master: GcmMasterKeys256, r: u48) GcmSessionKeys256 {
    var keys: GcmSessionKeys256 = undefined;
    deriveKeyFor(Aes256, gcm_salt_length, &keys.key, master.key, &master.salt, 0x00, r);
    deriveKeyFor(Aes256, gcm_salt_length, &keys.salt, master.key, &master.salt, 0x02, r);
    return keys;
}

pub fn deriveGcm256SrtcpSessionKeys(master: GcmMasterKeys256) GcmSessionKeys256 {
    return deriveGcm256SrtcpSessionKeysAt(master, 0);
}

pub fn deriveGcm256SrtcpSessionKeysForIndex(master: GcmMasterKeys256, kdr: u32, index: u48) GcmSessionKeys256 {
    return deriveGcm256SrtcpSessionKeysAt(master, rateIndex(kdr, index));
}

fn deriveGcm256SrtcpSessionKeysAt(master: GcmMasterKeys256, r: u48) GcmSessionKeys256 {
    var keys: GcmSessionKeys256 = undefined;
    deriveKeyFor(Aes256, gcm_salt_length, &keys.key, master.key, &master.salt, 0x03, r);
    deriveKeyFor(Aes256, gcm_salt_length, &keys.salt, master.key, &master.salt, 0x05, r);
    return keys;
}

pub const ExportedGcmKeys256 = struct {
    client: GcmMasterKeys256,
    server: GcmMasterKeys256,
};

/// DTLS-SRTP export for AES-256-GCM: 2*(32+12) = 88 bytes.
pub fn exportGcm256MasterKeys(
    master_secret: []const u8,
    client_random: *const [32]u8,
    server_random: *const [32]u8,
) ExportedGcmKeys256 {
    var seed: [64]u8 = undefined;
    @memcpy(seed[0..32], client_random);
    @memcpy(seed[32..64], server_random);

    var material: [2 * (gcm_key_length_256 + gcm_salt_length)]u8 = undefined;
    dtls.prf(&material, master_secret, "EXTRACTOR-dtls_srtp", &seed);

    var keys: ExportedGcmKeys256 = undefined;
    @memcpy(&keys.client.key, material[0..gcm_key_length_256]);
    @memcpy(&keys.server.key, material[gcm_key_length_256..][0..gcm_key_length_256]);
    @memcpy(&keys.client.salt, material[2 * gcm_key_length_256 ..][0..gcm_salt_length]);
    @memcpy(&keys.server.salt, material[2 * gcm_key_length_256 + gcm_salt_length ..][0..gcm_salt_length]);
    return keys;
}

// ---------------------------------------------------------------------------
// DTLS-SRTP exporter (RFC 5764 section 4.2)
// ---------------------------------------------------------------------------

pub const ExportedKeys = struct {
    client: MasterKeys,
    server: MasterKeys,
};

/// Exports 2*(key+salt) bytes with the `EXTRACTOR-dtls_srtp` label. The order
/// is client key, server key, client salt, server salt.
pub fn exportMasterKeys(
    master_secret: []const u8,
    client_random: *const [32]u8,
    server_random: *const [32]u8,
) ExportedKeys {
    var seed: [64]u8 = undefined;
    @memcpy(seed[0..32], client_random);
    @memcpy(seed[32..64], server_random);

    var material: [2 * (cipher_key_length + salt_length)]u8 = undefined;
    dtls.prf(&material, master_secret, "EXTRACTOR-dtls_srtp", &seed);

    var keys: ExportedKeys = undefined;
    @memcpy(&keys.client.key, material[0..cipher_key_length]);
    @memcpy(&keys.server.key, material[cipher_key_length..][0..cipher_key_length]);
    @memcpy(&keys.client.salt, material[2 * cipher_key_length ..][0..salt_length]);
    @memcpy(&keys.server.salt, material[2 * cipher_key_length + salt_length ..][0..salt_length]);
    return keys;
}

// ---------------------------------------------------------------------------
// AES-CM
// ---------------------------------------------------------------------------

/// Fills `out` with the AES-CM keystream starting at `iv`.
pub fn aesCmKeystream(iv: [16]u8, key: [cipher_key_length]u8, out: []u8) void {
    aesCmKeystreamFor(Aes128, iv, key, out);
}

fn aesCmKeystreamFor(comptime Aes: type, iv: [16]u8, key: [Aes.key_bits / 8]u8, out: []u8) void {
    const cipher = Aes.initEnc(key);
    var counter = iv;
    var offset: usize = 0;
    while (offset < out.len) {
        var block: [16]u8 = undefined;
        cipher.encrypt(&block, &counter);
        const take = @min(16, out.len - offset);
        @memcpy(out[offset..][0..take], block[0..take]);
        incrementCounter(&counter);
        offset += take;
    }
}

fn xorKeystream(iv: [16]u8, key: [cipher_key_length]u8, data: []u8) void {
    const cipher = Aes128.initEnc(key);
    var counter = iv;
    var offset: usize = 0;
    while (offset < data.len) {
        var block: [16]u8 = undefined;
        cipher.encrypt(&block, &counter);
        const take = @min(16, data.len - offset);
        for (data[offset..][0..take], block[0..take]) |*byte, mask| byte.* ^= mask;
        incrementCounter(&counter);
        offset += take;
    }
}

fn incrementCounter(counter: *[16]u8) void {
    var index: usize = 16;
    while (index > 0) {
        index -= 1;
        counter[index] +%= 1;
        if (counter[index] != 0) break;
    }
}

/// `IV = (salt * 2^16) XOR (SSRC * 2^64) XOR (index * 2^16)`.
fn packetIv(salt: [salt_length]u8, ssrc: u32, index: u48) [16]u8 {
    var iv: [16]u8 = @splat(0);
    @memcpy(iv[0..salt_length], &salt);

    // SSRC occupies bytes 8..12 and the 48-bit index bytes 10..16.
    iv[8] ^= @truncate(ssrc >> 24);
    iv[9] ^= @truncate(ssrc >> 16);
    iv[10] ^= @truncate(ssrc >> 8);
    iv[11] ^= @truncate(ssrc);

    iv[10] ^= @truncate(index >> 40);
    iv[11] ^= @truncate(index >> 32);
    iv[12] ^= @truncate(index >> 24);
    iv[13] ^= @truncate(index >> 16);
    iv[14] ^= @truncate(index >> 8);
    iv[15] ^= @truncate(index);
    return iv;
}

// ---------------------------------------------------------------------------
// Packet protection
// ---------------------------------------------------------------------------

pub const Context = struct {
    keys: SessionKeys,
    ssrc: u32,
    /// Rollover counter. One is enough for a lesson; a real receiver updates
    /// it when the 16-bit sequence number wraps.
    roc: u32 = 0,
    tag_length: usize = auth_tag_length,
    /// Master Key Identifier. Empty when the key management did not negotiate
    /// one. On receive it is compared with the value in the packet.
    mki: []const u8 = &.{},
};

/// Encrypts the RTP payload and appends the authentication tag. The RTP header
/// stays in the clear. The caller owns the result.
pub fn protect(gpa: std.mem.Allocator, context: Context, packet: []const u8) Error![]u8 {
    if (context.tag_length == 0 or context.tag_length > auth_key_length) {
        return error.InvalidTagLength;
    }
    const header_length = try rtpHeaderLength(packet);
    if (readU32(packet[8..12]) != context.ssrc) return error.InvalidPacket;

    const sequence = readU16(packet[2..4]);
    const index = (@as(u48, context.roc) << 16) | sequence;

    const out = try gpa.alloc(u8, packet.len + context.mki.len + context.tag_length);
    errdefer gpa.free(out);
    @memcpy(out[0..packet.len], packet);

    xorKeystream(packetIv(context.keys.salt, context.ssrc, index), context.keys.cipher_key, out[header_length..packet.len]);

    // The MKI is neither encrypted nor authenticated (RFC 3711 figure 1).
    @memcpy(out[packet.len..][0..context.mki.len], context.mki);

    const tag = authenticationTag(context, out[0..packet.len]);
    @memcpy(out[packet.len + context.mki.len ..][0..context.tag_length], tag[0..context.tag_length]);
    return out;
}

/// Verifies the tag (constant time) and decrypts the payload. The caller owns
/// the result.
pub fn unprotect(gpa: std.mem.Allocator, context: Context, srtp_packet: []const u8) Error![]u8 {
    if (context.tag_length == 0 or context.tag_length > auth_key_length) {
        return error.InvalidTagLength;
    }
    if (srtp_packet.len < 12 + context.mki.len + context.tag_length) return error.Truncated;

    const authenticated_length = srtp_packet.len - context.tag_length - context.mki.len;
    const received_mki = srtp_packet[authenticated_length..][0..context.mki.len];
    if (!std.mem.eql(u8, received_mki, context.mki)) return error.MkiMismatch;

    const received = srtp_packet[authenticated_length + context.mki.len ..];
    const expected = authenticationTag(context, srtp_packet[0..authenticated_length]);

    var difference: u8 = 0;
    for (received, 0..) |byte, index| difference |= byte ^ expected[index];
    if (difference != 0) return error.AuthenticationFailed;

    const header_length = try rtpHeaderLength(srtp_packet[0..authenticated_length]);
    if (authenticated_length < header_length) return error.Truncated;
    if (readU32(srtp_packet[8..12]) != context.ssrc) return error.InvalidPacket;

    const sequence = readU16(srtp_packet[2..4]);
    const index = (@as(u48, context.roc) << 16) | sequence;

    const out = try gpa.alloc(u8, authenticated_length);
    @memcpy(out, srtp_packet[0..authenticated_length]);
    xorKeystream(packetIv(context.keys.salt, context.ssrc, index), context.keys.cipher_key, out[header_length..]);
    return out;
}

fn authenticationTag(context: Context, authenticated: []const u8) [auth_key_length]u8 {
    var hmac = HmacSha1.init(&context.keys.auth_key);
    hmac.update(authenticated);
    var roc: [4]u8 = undefined;
    std.mem.writeInt(u32, &roc, context.roc, .big);
    hmac.update(&roc);

    var tag: [auth_key_length]u8 = undefined;
    hmac.final(&tag);
    return tag;
}

// ---------------------------------------------------------------------------
// SRTCP (RFC 3711 section 3.4)
// ---------------------------------------------------------------------------

pub const RtcpContext = struct {
    keys: SrtcpKeys,
    tag_length: usize = auth_tag_length,
    /// Expected MKI, compared on receive and appended on send.
    mki: []const u8 = &.{},
};

pub const DecodedRtcp = struct {
    packet: []u8,
    index: u31,
    encrypted: bool,

    pub fn deinit(self: *DecodedRtcp, gpa: std.mem.Allocator) void {
        gpa.free(self.packet);
        self.* = undefined;
    }
};

/// Protects an RTCP compound packet. The first eight octets stay in the clear,
/// bytes 8..end are encrypted, then `E||index` and the tag are appended. The
/// caller owns the result and is responsible for incrementing `srtcp_index`.
pub fn protectRtcp(
    gpa: std.mem.Allocator,
    context: RtcpContext,
    srtcp_index: u31,
    rtcp_packet: []const u8,
) Error![]u8 {
    if (context.tag_length == 0 or context.tag_length > auth_key_length) {
        return error.InvalidTagLength;
    }
    if (rtcp_packet.len < 8) return error.Truncated;

    const out = try gpa.alloc(u8, rtcp_packet.len + 4 + context.mki.len + context.tag_length);
    errdefer gpa.free(out);
    @memcpy(out[0..rtcp_packet.len], rtcp_packet);

    const ssrc = readU32(rtcp_packet[4..8]);
    xorKeystream(
        packetIv(context.keys.salt, ssrc, @as(u48, srtcp_index)),
        context.keys.cipher_key,
        out[8..rtcp_packet.len],
    );

    const field: u32 = (@as(u32, 1) << 31) | @as(u32, srtcp_index);
    std.mem.writeInt(u32, out[rtcp_packet.len..][0..4], field, .big);
    @memcpy(out[rtcp_packet.len + 4 ..][0..context.mki.len], context.mki);

    const tag = srtcpAuthenticationTag(context, out[0 .. rtcp_packet.len + 4]);
    @memcpy(out[rtcp_packet.len + 4 + context.mki.len ..][0..context.tag_length], tag[0..context.tag_length]);
    return out;
}

/// Verifies and decrypts an SRTCP packet. `E=0` packets are authenticated but
/// returned with their payload untouched.
pub fn unprotectRtcp(gpa: std.mem.Allocator, context: RtcpContext, packet: []const u8) Error!DecodedRtcp {
    if (context.tag_length == 0 or context.tag_length > auth_key_length) {
        return error.InvalidTagLength;
    }
    if (packet.len < 8 + 4 + context.mki.len + context.tag_length) return error.Truncated;

    const authenticated_length = packet.len - context.tag_length - context.mki.len;
    const received_mki = packet[authenticated_length..][0..context.mki.len];
    if (!std.mem.eql(u8, received_mki, context.mki)) return error.MkiMismatch;

    const expected = srtcpAuthenticationTag(context, packet[0..authenticated_length]);
    const received = packet[authenticated_length + context.mki.len ..];
    var difference: u8 = 0;
    for (received, 0..) |byte, index| difference |= byte ^ expected[index];
    if (difference != 0) return error.AuthenticationFailed;

    const field = readU32(packet[authenticated_length - 4 ..][0..4]);
    const encrypted = (field & 0x8000_0000) != 0;
    const srtcp_index: u31 = @truncate(field);

    const out_length = authenticated_length - 4;
    const out = try gpa.alloc(u8, out_length);
    errdefer gpa.free(out);
    @memcpy(out, packet[0..out_length]);

    if (encrypted) {
        if (out_length < 8) return error.Truncated;
        const ssrc = readU32(out[4..8]);
        xorKeystream(
            packetIv(context.keys.salt, ssrc, @as(u48, srtcp_index)),
            context.keys.cipher_key,
            out[8..],
        );
    }

    return .{ .packet = out, .index = srtcp_index, .encrypted = encrypted };
}

fn srtcpAuthenticationTag(context: RtcpContext, authenticated: []const u8) [auth_key_length]u8 {
    var hmac = HmacSha1.init(&context.keys.auth_key);
    hmac.update(authenticated);
    var tag: [auth_key_length]u8 = undefined;
    hmac.final(&tag);
    return tag;
}

// ---------------------------------------------------------------------------
// AES-GCM packet protection (RFC 7714)
// ---------------------------------------------------------------------------

pub fn GcmContextFor(comptime key_len: usize) type {
    return struct {
        keys: GcmKeys(key_len),
        ssrc: u32,
        /// Rollover counter; the caller advances it when the sequence wraps.
        roc: u32 = 0,
        /// Optional Master Key Identifier. RFC 7714 section 8.2 places it after
        /// the AEAD tag and treats it as raw (unauthenticated) data.
        mki: []const u8 = &.{},
    };
}

pub const GcmContext = GcmContextFor(gcm_key_length);
pub const GcmContext256 = GcmContextFor(gcm_key_length_256);

fn gcmSrtpIv(salt: [gcm_salt_length]u8, ssrc: u32, roc: u32, sequence: u16) [gcm_salt_length]u8 {
    var iv = salt;
    iv[2] ^= @truncate(ssrc >> 24);
    iv[3] ^= @truncate(ssrc >> 16);
    iv[4] ^= @truncate(ssrc >> 8);
    iv[5] ^= @truncate(ssrc);
    iv[6] ^= @truncate(roc >> 24);
    iv[7] ^= @truncate(roc >> 16);
    iv[8] ^= @truncate(roc >> 8);
    iv[9] ^= @truncate(roc);
    iv[10] ^= @truncate(sequence >> 8);
    iv[11] ^= @truncate(sequence);
    return iv;
}

fn gcmSrtcpIv(salt: [gcm_salt_length]u8, ssrc: u32, index: u31) [gcm_salt_length]u8 {
    var iv = salt;
    iv[2] ^= @truncate(ssrc >> 24);
    iv[3] ^= @truncate(ssrc >> 16);
    iv[4] ^= @truncate(ssrc >> 8);
    iv[5] ^= @truncate(ssrc);
    const field: u32 = @as(u32, index);
    iv[8] ^= @truncate(field >> 24);
    iv[9] ^= @truncate(field >> 16);
    iv[10] ^= @truncate(field >> 8);
    iv[11] ^= @truncate(field);
    return iv;
}

fn gcmProtect(
    comptime Aead: type,
    gpa: std.mem.Allocator,
    keys: anytype,
    ssrc: u32,
    roc: u32,
    packet: []const u8,
    mki: []const u8,
) Error![]u8 {
    const header_length = try rtpHeaderLength(packet);
    if (readU32(packet[8..12]) != ssrc) return error.InvalidPacket;

    const sequence = readU16(packet[2..4]);
    const iv = gcmSrtpIv(keys.salt, ssrc, roc, sequence);

    const out = try gpa.alloc(u8, packet.len + gcm_tag_length + mki.len);
    errdefer gpa.free(out);
    @memcpy(out[0..header_length], packet[0..header_length]);

    var tag: [gcm_tag_length]u8 = undefined;
    Aead.encrypt(
        out[header_length..packet.len],
        &tag,
        packet[header_length..],
        packet[0..header_length],
        iv,
        keys.key,
    );
    @memcpy(out[packet.len..][0..gcm_tag_length], &tag);

    // RFC 7714 section 8.2: the MKI follows the cipher (tag included) and is
    // neither encrypted nor authenticated.
    @memcpy(out[packet.len + gcm_tag_length ..][0..mki.len], mki);
    return out;
}

/// Encrypts and tags an RTP packet with AES-128-GCM. The RTP header is the
/// AAD; the tag is the full 16 bytes required by RFC 7714.
pub fn protectGcm(gpa: std.mem.Allocator, context: GcmContext, packet: []const u8) Error![]u8 {
    return gcmProtect(Aes128Gcm, gpa, context.keys, context.ssrc, context.roc, packet, context.mki);
}

pub fn protectGcm256(gpa: std.mem.Allocator, context: GcmContext256, packet: []const u8) Error![]u8 {
    return gcmProtect(Aes256Gcm, gpa, context.keys, context.ssrc, context.roc, packet, context.mki);
}

fn gcmUnprotect(
    comptime Aead: type,
    gpa: std.mem.Allocator,
    keys: anytype,
    ssrc: u32,
    roc: u32,
    packet: []const u8,
    mki: []const u8,
) Error![]u8 {
    if (packet.len < 12 + gcm_tag_length + mki.len) return error.Truncated;
    const header_length = try rtpHeaderLength(packet);
    if (packet.len < header_length + gcm_tag_length + mki.len) return error.Truncated;
    if (readU32(packet[8..12]) != ssrc) return error.InvalidPacket;

    const authenticated_end = packet.len - mki.len;
    if (!std.mem.eql(u8, packet[authenticated_end..], mki)) return error.MkiMismatch;

    const sequence = readU16(packet[2..4]);
    const iv = gcmSrtpIv(keys.salt, ssrc, roc, sequence);
    const tag_start = authenticated_end - gcm_tag_length;
    const tag = packet[tag_start..][0..gcm_tag_length].*;
    const ciphertext_length = tag_start - header_length;

    const out = try gpa.alloc(u8, tag_start);
    errdefer gpa.free(out);
    @memcpy(out[0..header_length], packet[0..header_length]);
    Aead.decrypt(
        out[header_length..],
        packet[header_length..][0..ciphertext_length],
        tag,
        packet[0..header_length],
        iv,
        keys.key,
    ) catch return error.AuthenticationFailed;
    return out;
}

/// Verifies the GCM tag and decrypts the AES-128-GCM payload.
pub fn unprotectGcm(gpa: std.mem.Allocator, context: GcmContext, packet: []const u8) Error![]u8 {
    return gcmUnprotect(Aes128Gcm, gpa, context.keys, context.ssrc, context.roc, packet, context.mki);
}

pub fn unprotectGcm256(gpa: std.mem.Allocator, context: GcmContext256, packet: []const u8) Error![]u8 {
    return gcmUnprotect(Aes256Gcm, gpa, context.keys, context.ssrc, context.roc, packet, context.mki);
}

fn gcmProtectRtcp(
    comptime Aead: type,
    gpa: std.mem.Allocator,
    keys: anytype,
    srtcp_index: u31,
    encrypt_payload: bool,
    rtcp_packet: []const u8,
    mki: []const u8,
) Error![]u8 {
    if (rtcp_packet.len < 8) return error.Truncated;

    const ssrc = readU32(rtcp_packet[4..8]);
    const iv = gcmSrtcpIv(keys.salt, ssrc, srtcp_index);
    const field: u32 = (@as(u32, @intFromBool(encrypt_payload)) << 31) | @as(u32, srtcp_index);

    const plaintext_length = rtcp_packet.len - 8;
    const trailing = 4 + mki.len;
    const out_length: usize = if (encrypt_payload)
        8 + plaintext_length + gcm_tag_length + trailing
    else
        rtcp_packet.len + gcm_tag_length + trailing;
    const out = try gpa.alloc(u8, out_length);
    errdefer gpa.free(out);

    var tag: [gcm_tag_length]u8 = undefined;
    if (encrypt_payload) {
        var aad: [12]u8 = undefined;
        @memcpy(aad[0..8], rtcp_packet[0..8]);
        std.mem.writeInt(u32, aad[8..12], field, .big);

        @memcpy(out[0..8], rtcp_packet[0..8]);
        Aead.encrypt(out[8..][0..plaintext_length], &tag, rtcp_packet[8..], &aad, iv, keys.key);
        @memcpy(out[8 + plaintext_length ..][0..gcm_tag_length], &tag);
    } else {
        const aad = try gpa.alloc(u8, rtcp_packet.len + 4);
        defer gpa.free(aad);
        @memcpy(aad[0..rtcp_packet.len], rtcp_packet);
        std.mem.writeInt(u32, aad[rtcp_packet.len..][0..4], field, .big);

        @memcpy(out[0..rtcp_packet.len], rtcp_packet);
        Aead.encrypt(out[0..0], &tag, rtcp_packet[0..0], aad, iv, keys.key);
        @memcpy(out[rtcp_packet.len..][0..gcm_tag_length], &tag);
    }

    // [RTCP | cipher+tag | E||index | MKI]
    const field_offset = out.len - mki.len - 4;
    std.mem.writeInt(u32, out[field_offset..][0..4], field, .big);
    @memcpy(out[out.len - mki.len ..][0..mki.len], mki);
    return out;
}

pub fn protectRtcpGcm(
    gpa: std.mem.Allocator,
    keys: GcmSessionKeys,
    srtcp_index: u31,
    encrypt_payload: bool,
    rtcp_packet: []const u8,
) Error![]u8 {
    return gcmProtectRtcp(Aes128Gcm, gpa, keys, srtcp_index, encrypt_payload, rtcp_packet, &.{});
}

pub fn protectRtcpGcmWithMki(
    gpa: std.mem.Allocator,
    keys: GcmSessionKeys,
    srtcp_index: u31,
    encrypt_payload: bool,
    rtcp_packet: []const u8,
    mki: []const u8,
) Error![]u8 {
    return gcmProtectRtcp(Aes128Gcm, gpa, keys, srtcp_index, encrypt_payload, rtcp_packet, mki);
}

pub fn protectRtcpGcm256(
    gpa: std.mem.Allocator,
    keys: GcmSessionKeys256,
    srtcp_index: u31,
    encrypt_payload: bool,
    rtcp_packet: []const u8,
) Error![]u8 {
    return gcmProtectRtcp(Aes256Gcm, gpa, keys, srtcp_index, encrypt_payload, rtcp_packet, &.{});
}

pub fn protectRtcpGcm256WithMki(
    gpa: std.mem.Allocator,
    keys: GcmSessionKeys256,
    srtcp_index: u31,
    encrypt_payload: bool,
    rtcp_packet: []const u8,
    mki: []const u8,
) Error![]u8 {
    return gcmProtectRtcp(Aes256Gcm, gpa, keys, srtcp_index, encrypt_payload, rtcp_packet, mki);
}

fn gcmUnprotectRtcp(
    comptime Aead: type,
    gpa: std.mem.Allocator,
    keys: anytype,
    packet: []const u8,
    mki: []const u8,
) Error!DecodedRtcp {
    if (packet.len < 8 + gcm_tag_length + 4 + mki.len) return error.Truncated;

    const authenticated_end = packet.len - mki.len;
    if (!std.mem.eql(u8, packet[authenticated_end..], mki)) return error.MkiMismatch;

    const field = readU32(packet[authenticated_end - 4 ..][0..4]);
    const encrypted = (field & 0x8000_0000) != 0;
    const srtcp_index: u31 = @truncate(field);
    const tag_start = authenticated_end - 4 - gcm_tag_length;
    const tag = packet[tag_start..][0..gcm_tag_length].*;
    const ssrc = readU32(packet[4..8]);
    const iv = gcmSrtcpIv(keys.salt, ssrc, srtcp_index);

    if (encrypted) {
        if (tag_start < 8) return error.Truncated;
        const ciphertext_length = tag_start - 8;
        var aad: [12]u8 = undefined;
        @memcpy(aad[0..8], packet[0..8]);
        std.mem.writeInt(u32, aad[8..12], field, .big);

        const out = try gpa.alloc(u8, 8 + ciphertext_length);
        errdefer gpa.free(out);
        @memcpy(out[0..8], packet[0..8]);
        Aead.decrypt(
            out[8..],
            packet[8..][0..ciphertext_length],
            tag,
            &aad,
            iv,
            keys.key,
        ) catch return error.AuthenticationFailed;
        return .{ .packet = out, .index = srtcp_index, .encrypted = true };
    }

    const aad = try gpa.alloc(u8, tag_start + 4);
    defer gpa.free(aad);
    @memcpy(aad[0..tag_start], packet[0..tag_start]);
    std.mem.writeInt(u32, aad[tag_start..][0..4], field, .big);

    const out = try gpa.alloc(u8, tag_start);
    errdefer gpa.free(out);
    @memcpy(out, packet[0..tag_start]);
    Aead.decrypt(out[0..0], packet[0..0], tag, aad, iv, keys.key) catch return error.AuthenticationFailed;
    return .{ .packet = out, .index = srtcp_index, .encrypted = false };
}

pub fn unprotectRtcpGcm(
    gpa: std.mem.Allocator,
    keys: GcmSessionKeys,
    packet: []const u8,
) Error!DecodedRtcp {
    return gcmUnprotectRtcp(Aes128Gcm, gpa, keys, packet, &.{});
}

pub fn unprotectRtcpGcmWithMki(
    gpa: std.mem.Allocator,
    keys: GcmSessionKeys,
    packet: []const u8,
    mki: []const u8,
) Error!DecodedRtcp {
    return gcmUnprotectRtcp(Aes128Gcm, gpa, keys, packet, mki);
}

pub fn unprotectRtcpGcm256(
    gpa: std.mem.Allocator,
    keys: GcmSessionKeys256,
    packet: []const u8,
) Error!DecodedRtcp {
    return gcmUnprotectRtcp(Aes256Gcm, gpa, keys, packet, &.{});
}

pub fn unprotectRtcpGcm256WithMki(
    gpa: std.mem.Allocator,
    keys: GcmSessionKeys256,
    packet: []const u8,
    mki: []const u8,
) Error!DecodedRtcp {
    return gcmUnprotectRtcp(Aes256Gcm, gpa, keys, packet, mki);
}

// ---------------------------------------------------------------------------
// Replay window and index estimation (RFC 3711 sections 3.3.1, 3.3.2)
// ---------------------------------------------------------------------------

/// Sliding replay window with the RFC minimum of 64 indices. `bitmap` bit 0 is
/// `highest`, bit d is `highest - d`.
pub const ReplayWindow = struct {
    pub const window_size = 64;

    pub const ReplayError = error{Replayed};

    highest: u64 = 0,
    bitmap: u64 = 0,
    initialised: bool = false,

    /// Accepts `index` exactly once. Returns `error.Replayed` for a duplicate
    /// or for a packet older than the window.
    pub fn checkAndUpdate(self: *ReplayWindow, index: u64) ReplayError!void {
        if (!self.initialised) {
            self.initialised = true;
            self.highest = index;
            self.bitmap = 1;
            return;
        }

        if (index > self.highest) {
            const shift = index - self.highest;
            if (shift >= window_size) {
                self.bitmap = 1;
            } else {
                self.bitmap = (self.bitmap << @intCast(shift)) | 1;
            }
            self.highest = index;
            return;
        }

        const distance = self.highest - index;
        if (distance >= window_size) return error.Replayed;
        const mask = @as(u64, 1) << @intCast(distance);
        if ((self.bitmap & mask) != 0) return error.Replayed;
        self.bitmap |= mask;
    }
};

/// Tracks the rollover counter and highest sequence number of an SRTP stream.
/// `estimate` implements the appendix A comparison; `accept` applies the
/// section 3.3.1 update after the packet has been authenticated.
pub const IndexEstimator = struct {
    roc: u32 = 0,
    highest_sequence: u16 = 0,
    initialised: bool = false,

    pub const Estimated = struct {
        roc: u32,
        sequence: u16,

        pub fn index(self: Estimated) u48 {
            return (@as(u48, self.roc) << 16) | self.sequence;
        }
    };

    pub fn estimate(self: *const IndexEstimator, sequence: u16) Estimated {
        var roc = self.roc;
        if (self.initialised) {
            const last: i32 = self.highest_sequence;
            const current: i32 = sequence;
            if (last < 32768) {
                if (current - last > 32768) roc -%= 1;
            } else {
                if (last - 32768 > current) roc +%= 1;
            }
        }
        return .{ .roc = roc, .sequence = sequence };
    }

    pub fn accept(self: *IndexEstimator, estimated: Estimated) void {
        if (!self.initialised) {
            self.initialised = true;
            self.roc = estimated.roc;
            self.highest_sequence = estimated.sequence;
            return;
        }

        const difference = estimated.roc -% self.roc;
        if (difference == 0) {
            if (estimated.sequence > self.highest_sequence) {
                self.highest_sequence = estimated.sequence;
            }
        } else if (difference == 1) {
            self.roc = estimated.roc;
            self.highest_sequence = estimated.sequence;
        }
        // A ROC-1 estimate is a late packet: keep the current state.
    }
};

fn rtpHeaderLength(packet: []const u8) Error!usize {
    if (packet.len < 12) return error.Truncated;

    const csrc_count: usize = packet[0] & 0x0f;
    var length: usize = 12 + 4 * csrc_count;
    if ((packet[0] & 0x10) != 0) {
        if (packet.len < length + 4) return error.Truncated;
        const words = readU16(packet[length + 2 ..][0..2]);
        length += 4 + 4 * @as(usize, words);
    }
    if (packet.len < length) return error.Truncated;
    return length;
}

fn readU16(data: *const [2]u8) u16 {
    return std.mem.readInt(u16, data, .big);
}

fn readU32(data: *const [4]u8) u32 {
    return std.mem.readInt(u32, data, .big);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn hexToArray(comptime length: usize, comptime text: []const u8) [length]u8 {
    return comptime blk: {
        var out: [length]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, text) catch @compileError("invalid hex fixture");
        break :blk out;
    };
}

fn expectHex(expected_hex: []const u8, actual: []const u8) !void {
    var buffer: [256]u8 = undefined;
    const expected = try std.fmt.hexToBytes(buffer[0 .. expected_hex.len / 2], expected_hex);
    try std.testing.expectEqualSlices(u8, expected, actual);
}

test "key derivation matches the RFC 3711 vectors" {
    const master = MasterKeys{
        .key = hexToArray(16, "E1F97A0D3E018BE0D64FA32C06DE4139"),
        .salt = hexToArray(14, "0EC675AD498AFEEBB6960B3AABE6"),
    };
    const keys = deriveSessionKeys(master);

    try expectHex("C61E7A93744F39EE10734AFE3FF7A087", &keys.cipher_key);
    try expectHex("30CBBC08863D8C85D49DB34A9AE1", &keys.salt);
    try expectHex("CEBE321F6FF7716B6FD4AB49AF256A156D38BAA4", &keys.auth_key);
}

test "AES-CM keystream matches RFC 3711 B.2" {
    const key = hexToArray(16, "2B7E151628AED2A6ABF7158809CF4F3C");
    // The RFC lists the salt already shifted left by 16 bits.
    const iv = hexToArray(16, "F0F1F2F3F4F5F6F7F8F9FAFBFCFD0000");

    var stream: [32]u8 = undefined;
    aesCmKeystream(iv, key, &stream);
    try expectHex(
        "E03EAD0935C95E80E166B16DD92B4EB4" ++
            "D23513162B02D0F72A43A2FE4A5F97AB",
        &stream,
    );
}

fn testKeys() SessionKeys {
    return deriveSessionKeys(.{
        .key = hexToArray(16, "E1F97A0D3E018BE0D64FA32C06DE4139"),
        .salt = hexToArray(14, "0EC675AD498AFEEBB6960B3AABE6"),
    });
}

test "srtp protects only the payload and round trips" {
    const gpa = std.testing.allocator;
    const context = Context{ .keys = testKeys(), .ssrc = 0x1234_5678 };

    const payload = "opus frame: 20 ms of audio";
    const packet = try rtp.build(gpa, .{
        .payload_type = 111,
        .sequence = 1000,
        .timestamp = 96_000,
        .ssrc = context.ssrc,
    }, payload);
    defer gpa.free(packet);

    const protected = try protect(gpa, context, packet);
    defer gpa.free(protected);

    try std.testing.expectEqual(packet.len + auth_tag_length, protected.len);
    try std.testing.expectEqualSlices(u8, packet[0..12], protected[0..12]);
    try std.testing.expect(!std.mem.eql(u8, payload, protected[12..][0..payload.len]));

    const plain = try unprotect(gpa, context, protected);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, packet, plain);
}

test "srtp rejects tampering and truncation" {
    const gpa = std.testing.allocator;
    const context = Context{ .keys = testKeys(), .ssrc = 0x1234_5678 };

    const packet = try rtp.build(gpa, .{
        .payload_type = 111,
        .sequence = 7,
        .timestamp = 6720,
        .ssrc = context.ssrc,
    }, "payload");
    defer gpa.free(packet);

    const protected = try protect(gpa, context, packet);
    defer gpa.free(protected);

    // Payload bit flip.
    const payload_flip = try gpa.dupe(u8, protected);
    defer gpa.free(payload_flip);
    payload_flip[13] ^= 0x01;
    try std.testing.expectError(error.AuthenticationFailed, unprotect(gpa, context, payload_flip));

    // Header bit flip (the header is authenticated but not encrypted).
    const header_flip = try gpa.dupe(u8, protected);
    defer gpa.free(header_flip);
    header_flip[1] ^= 0x01;
    try std.testing.expectError(error.AuthenticationFailed, unprotect(gpa, context, header_flip));

    // A different SSRC is rejected once the tag has verified.
    var wrong_ssrc = context;
    wrong_ssrc.ssrc = 0x8765_4321;
    try std.testing.expectError(error.InvalidPacket, unprotect(gpa, wrong_ssrc, protected));

    // Every proper prefix must fail without panicking or returning plaintext.
    var prefix: usize = 0;
    while (prefix < protected.len) : (prefix += 1) {
        if (unprotect(gpa, context, protected[0..prefix])) |plain| {
            gpa.free(plain);
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "srtp appends an unauthenticated MKI" {
    const gpa = std.testing.allocator;
    const mki = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const context = Context{ .keys = testKeys(), .ssrc = 0x1122_3344, .mki = &mki };

    const packet = try rtp.build(gpa, .{
        .sequence = 42,
        .timestamp = 4032,
        .ssrc = context.ssrc,
    }, "mki payload");
    defer gpa.free(packet);

    const protected = try protect(gpa, context, packet);
    defer gpa.free(protected);

    // Layout is [RTP | MKI | tag].
    try std.testing.expectEqual(packet.len + mki.len + auth_tag_length, protected.len);
    try std.testing.expectEqualSlices(u8, &mki, protected[packet.len..][0..mki.len]);

    const plain = try unprotect(gpa, context, protected);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, packet, plain);

    // The MKI is not part of the authenticated portion, so a corrupted MKI is
    // reported as a key mismatch rather than as an authentication failure.
    const wrong_mki = try gpa.dupe(u8, protected);
    defer gpa.free(wrong_mki);
    wrong_mki[packet.len] ^= 0x01;
    try std.testing.expectError(error.MkiMismatch, unprotect(gpa, context, wrong_mki));

    // A context without an MKI consumes the last four payload bytes as data,
    // so the tag no longer verifies.
    const no_mki = Context{ .keys = testKeys(), .ssrc = context.ssrc };
    try std.testing.expectError(error.AuthenticationFailed, unprotect(gpa, no_mki, protected));
}

test "srtp supports the 32-bit tag profile" {
    const gpa = std.testing.allocator;
    const context = Context{
        .keys = testKeys(),
        .ssrc = 1,
        .tag_length = short_auth_tag_length,
    };

    const packet = try rtp.build(gpa, .{ .sequence = 1, .ssrc = 1 }, "abc");
    defer gpa.free(packet);

    const protected = try protect(gpa, context, packet);
    defer gpa.free(protected);
    try std.testing.expectEqual(packet.len + short_auth_tag_length, protected.len);

    const plain = try unprotect(gpa, context, protected);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, packet, plain);
}

test "dtls exporter splits keys in RFC 5764 order" {
    const master_secret = hexToArray(48, "000102030405060708090a0b0c0d0e0f" ++
        "101112131415161718191a1b1c1d1e1f" ++
        "202122232425262728292a2b2c2d2e2f");
    const client_random = hexToArray(32, "00112233445566778899aabbccddeeff" ++
        "00112233445566778899aabbccddeeff");
    const server_random = hexToArray(32, "ffeeddccbbaa99887766554433221100" ++
        "ffeeddccbbaa99887766554433221100");

    const keys = exportMasterKeys(&master_secret, &client_random, &server_random);

    // The layout is deterministic: recomputing the PRF with the documented seed
    // must reproduce each field.
    var seed: [64]u8 = undefined;
    @memcpy(seed[0..32], &client_random);
    @memcpy(seed[32..64], &server_random);
    var material: [2 * (cipher_key_length + salt_length)]u8 = undefined;
    dtls.prf(&material, &master_secret, "EXTRACTOR-dtls_srtp", &seed);

    try std.testing.expectEqualSlices(u8, material[0..16], &keys.client.key);
    try std.testing.expectEqualSlices(u8, material[16..32], &keys.server.key);
    try std.testing.expectEqualSlices(u8, material[32..46], &keys.client.salt);
    try std.testing.expectEqualSlices(u8, material[46..60], &keys.server.salt);
    try std.testing.expect(!std.mem.eql(u8, &keys.client.key, &keys.server.key));
}

test "packet index changes the keystream" {
    const gpa = std.testing.allocator;
    const keys = testKeys();

    var first = Context{ .keys = keys, .ssrc = 9, .roc = 0 };
    const one = try rtp.build(gpa, .{ .sequence = 1, .ssrc = 9 }, "same payload");
    defer gpa.free(one);
    const protected_one = try protect(gpa, first, one);
    defer gpa.free(protected_one);

    const two = try rtp.build(gpa, .{ .sequence = 2, .ssrc = 9 }, "same payload");
    defer gpa.free(two);
    const protected_two = try protect(gpa, first, two);
    defer gpa.free(protected_two);

    try std.testing.expect(!std.mem.eql(
        u8,
        protected_one[12..][0..12],
        protected_two[12..][0..12],
    ));

    // A packet protected under ROC 0 is not valid under ROC 1.
    first.roc = 1;
    try std.testing.expectError(error.AuthenticationFailed, unprotect(gpa, first, protected_one));
}

fn testMaster() MasterKeys {
    return .{
        .key = hexToArray(16, "E1F97A0D3E018BE0D64FA32C06DE4139"),
        .salt = hexToArray(14, "0EC675AD498AFEEBB6960B3AABE6"),
    };
}

test "srtcp round trips a compound packet" {
    const gpa = std.testing.allocator;
    const context = RtcpContext{ .keys = deriveSrtcpSessionKeys(testMaster()) };

    const sr = try rtcp.buildSenderReport(gpa, .{
        .sender_ssrc = 0x0102_0304,
        .packet_count = 10,
        .octet_count = 1600,
    });
    defer gpa.free(sr);
    const sdes = try rtcp.buildSdesCname(gpa, 0x0102_0304, "zig");
    defer gpa.free(sdes);
    const parts = [_][]const u8{ sr, sdes };
    const compound = try rtcp.concatenate(gpa, &parts);
    defer gpa.free(compound);

    const protected = try protectRtcp(gpa, context, 7, compound);
    defer gpa.free(protected);
    try std.testing.expectEqual(compound.len + 4 + auth_tag_length, protected.len);
    try std.testing.expectEqualSlices(u8, compound[0..8], protected[0..8]);
    try std.testing.expect((protected[compound.len] & 0x80) != 0);

    var decoded = try unprotectRtcp(gpa, context, protected);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(u31, 7), decoded.index);
    try std.testing.expect(decoded.encrypted);
    try std.testing.expectEqualSlices(u8, compound, decoded.packet);

    const packets = try rtcp.parseCompound(gpa, decoded.packet);
    defer rtcp.deinitPackets(gpa, packets);
    try std.testing.expectEqual(@as(usize, 2), packets.len);
    try std.testing.expectEqual(rtcp.packet_type.sender_report, packets[0].payload_type);
}

test "srtcp rejects tampering and accepts clear packets" {
    const gpa = std.testing.allocator;
    const context = RtcpContext{ .keys = deriveSrtcpSessionKeys(testMaster()) };

    const report = try rtcp.buildReceiverReport(gpa, .{ .reporter_ssrc = 0x1122_3344 });
    defer gpa.free(report);

    const protected = try protectRtcp(gpa, context, 3, report);
    defer gpa.free(protected);

    const tampered = try gpa.dupe(u8, protected);
    defer gpa.free(tampered);
    tampered[9] ^= 0x01;
    try std.testing.expectError(error.AuthenticationFailed, unprotectRtcp(gpa, context, tampered));

    try std.testing.expectError(error.Truncated, unprotectRtcp(gpa, context, protected[0..10]));

    // E=0: authentication only.
    const clear = try gpa.alloc(u8, report.len + 4 + auth_tag_length);
    defer gpa.free(clear);
    @memcpy(clear[0..report.len], report);
    std.mem.writeInt(u32, clear[report.len..][0..4], 11, .big);
    const tag = srtcpAuthenticationTag(context, clear[0 .. report.len + 4]);
    @memcpy(clear[report.len + 4 ..][0..auth_tag_length], tag[0..auth_tag_length]);

    var decoded = try unprotectRtcp(gpa, context, clear);
    defer decoded.deinit(gpa);
    try std.testing.expect(!decoded.encrypted);
    try std.testing.expectEqual(@as(u31, 11), decoded.index);
    try std.testing.expectEqualSlices(u8, report, decoded.packet);
}

test "srtcp appends and checks an MKI" {
    const gpa = std.testing.allocator;
    const mki = [_]u8{ 0x00, 0x00, 0x00, 0x02 };
    const context = RtcpContext{
        .keys = deriveSrtcpSessionKeys(testMaster()),
        .mki = &mki,
    };

    const report = try rtcp.buildReceiverReport(gpa, .{ .reporter_ssrc = 0x5566_7788 });
    defer gpa.free(report);

    const protected = try protectRtcp(gpa, context, 5, report);
    defer gpa.free(protected);

    // Layout is [RTCP | E||index | MKI | tag].
    try std.testing.expectEqual(report.len + 4 + mki.len + auth_tag_length, protected.len);
    try std.testing.expectEqualSlices(u8, &mki, protected[report.len + 4 ..][0..mki.len]);

    var decoded = try unprotectRtcp(gpa, context, protected);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(u31, 5), decoded.index);
    try std.testing.expectEqualSlices(u8, report, decoded.packet);

    const wrong_mki = try gpa.dupe(u8, protected);
    defer gpa.free(wrong_mki);
    wrong_mki[report.len + 4] ^= 0x80;
    try std.testing.expectError(error.MkiMismatch, unprotectRtcp(gpa, context, wrong_mki));

    const no_mki = RtcpContext{ .keys = context.keys };
    try std.testing.expectError(error.AuthenticationFailed, unprotectRtcp(gpa, no_mki, protected));
}

test "replay window rejects duplicates and packets older than 64" {
    var window: ReplayWindow = .{};

    try window.checkAndUpdate(100);
    try window.checkAndUpdate(99);
    try std.testing.expectError(error.Replayed, window.checkAndUpdate(99));
    try window.checkAndUpdate(101);

    // Jump 63 ahead: 101 stays inside the window, 100 falls out.
    try window.checkAndUpdate(164);
    try std.testing.expectError(error.Replayed, window.checkAndUpdate(101));
    try std.testing.expectError(error.Replayed, window.checkAndUpdate(100));

    // Unseen index inside the window is accepted.
    try window.checkAndUpdate(105);

    // A jump of 64 discards every older index.
    try window.checkAndUpdate(228);
    try std.testing.expectError(error.Replayed, window.checkAndUpdate(164));
    try window.checkAndUpdate(227);
}

test "index estimator handles sequence wrap and late packets" {
    var estimator: IndexEstimator = .{};

    var estimated = estimator.estimate(65530);
    try std.testing.expectEqual(@as(u32, 0), estimated.roc);
    try std.testing.expectEqual(@as(u48, 65530), estimated.index());
    estimator.accept(estimated);

    estimated = estimator.estimate(65535);
    try std.testing.expectEqual(@as(u32, 0), estimated.roc);
    estimator.accept(estimated);

    // 2 < 32767, so the sequence wrapped into ROC 1.
    estimated = estimator.estimate(2);
    try std.testing.expectEqual(@as(u32, 1), estimated.roc);
    try std.testing.expectEqual(@as(u48, 65538), estimated.index());
    estimator.accept(estimated);

    // 65534 is a late packet from ROC 0 and must not move the state back.
    estimated = estimator.estimate(65534);
    try std.testing.expectEqual(@as(u32, 0), estimated.roc);
    try std.testing.expectEqual(@as(u48, 65534), estimated.index());
    estimator.accept(estimated);
    try std.testing.expectEqual(@as(u32, 1), estimator.roc);
    try std.testing.expectEqual(@as(u16, 2), estimator.highest_sequence);

    // Forward progress inside the current ROC.
    estimated = estimator.estimate(5);
    try std.testing.expectEqual(@as(u32, 1), estimated.roc);
    estimator.accept(estimated);
    try std.testing.expectEqual(@as(u16, 5), estimator.highest_sequence);

    // A sequence just below the midpoint stays in the same ROC.
    estimated = estimator.estimate(32770);
    try std.testing.expectEqual(@as(u32, 1), estimated.roc);
}

const srtcp_vectors = @embedFile("srtcp_vectors.txt");

// Cross-check against `tools/srtcp_vectors.js`, which implements the same
// rules with Node's AES-CTR and HMAC rather than this module.
test "srtcp matches the Node-generated vector" {
    const gpa = std.testing.allocator;

    var master_key: [16]u8 = undefined;
    var master_salt: [14]u8 = undefined;
    var expected_cipher_key: [16]u8 = undefined;
    var expected_auth_key: [20]u8 = undefined;
    var expected_salt: [14]u8 = undefined;
    var gcm_master_key: [16]u8 = undefined;
    var gcm_master_salt: [12]u8 = undefined;
    var expected_gcm_key: [16]u8 = undefined;
    var expected_gcm_salt: [12]u8 = undefined;
    var gcm256_master_key: [32]u8 = undefined;
    var gcm256_master_salt: [12]u8 = undefined;
    var expected_gcm256_key: [32]u8 = undefined;
    var expected_gcm256_salt: [12]u8 = undefined;
    var index: u31 = 0;
    var rtcp_bytes: ?[]u8 = null;
    var srtcp_bytes: ?[]u8 = null;
    defer {
        if (rtcp_bytes) |bytes| gpa.free(bytes);
        if (srtcp_bytes) |bytes| gpa.free(bytes);
    }

    var lines = std.mem.splitScalar(u8, srtcp_vectors, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const name = fields.next() orelse continue;
        const value = fields.next() orelse continue;

        if (std.mem.eql(u8, name, "master_key")) {
            _ = std.fmt.hexToBytes(&master_key, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "master_salt")) {
            _ = std.fmt.hexToBytes(&master_salt, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "cipher_key")) {
            _ = std.fmt.hexToBytes(&expected_cipher_key, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "auth_key")) {
            _ = std.fmt.hexToBytes(&expected_auth_key, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "salt")) {
            _ = std.fmt.hexToBytes(&expected_salt, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "gcm_master_key")) {
            _ = std.fmt.hexToBytes(&gcm_master_key, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "gcm_master_salt")) {
            _ = std.fmt.hexToBytes(&gcm_master_salt, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "gcm_key")) {
            _ = std.fmt.hexToBytes(&expected_gcm_key, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "gcm_salt")) {
            _ = std.fmt.hexToBytes(&expected_gcm_salt, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "gcm256_master_key")) {
            _ = std.fmt.hexToBytes(&gcm256_master_key, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "gcm256_master_salt")) {
            _ = std.fmt.hexToBytes(&gcm256_master_salt, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "gcm256_key")) {
            _ = std.fmt.hexToBytes(&expected_gcm256_key, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "gcm256_salt")) {
            _ = std.fmt.hexToBytes(&expected_gcm256_salt, value) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "index")) {
            index = std.fmt.parseInt(u31, value, 10) catch return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, name, "rtcp")) {
            rtcp_bytes = try decodeHexAlloc(gpa, value);
        } else if (std.mem.eql(u8, name, "srtcp")) {
            srtcp_bytes = try decodeHexAlloc(gpa, value);
        }
    }

    const compound = rtcp_bytes orelse return error.TestUnexpectedResult;
    const expected = srtcp_bytes orelse return error.TestUnexpectedResult;

    const keys = deriveSrtcpSessionKeys(.{ .key = master_key, .salt = master_salt });
    try std.testing.expectEqualSlices(u8, &expected_cipher_key, &keys.cipher_key);
    try std.testing.expectEqualSlices(u8, &expected_auth_key, &keys.auth_key);
    try std.testing.expectEqualSlices(u8, &expected_salt, &keys.salt);

    const gcm_keys = deriveGcmSessionKeys(.{ .key = gcm_master_key, .salt = gcm_master_salt });
    try std.testing.expectEqualSlices(u8, &expected_gcm_key, &gcm_keys.key);
    try std.testing.expectEqualSlices(u8, &expected_gcm_salt, &gcm_keys.salt);

    const gcm256_keys = deriveGcm256SessionKeys(.{ .key = gcm256_master_key, .salt = gcm256_master_salt });
    try std.testing.expectEqualSlices(u8, &expected_gcm256_key, &gcm256_keys.key);
    try std.testing.expectEqualSlices(u8, &expected_gcm256_salt, &gcm256_keys.salt);

    const context = RtcpContext{ .keys = keys };
    const protected = try protectRtcp(gpa, context, index, compound);
    defer gpa.free(protected);
    try std.testing.expectEqualSlices(u8, expected, protected);

    var decoded = try unprotectRtcp(gpa, context, protected);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(index, decoded.index);
    try std.testing.expectEqualSlices(u8, compound, decoded.packet);
}

fn decodeHexAlloc(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, text.len / 2);
    errdefer gpa.free(out);
    _ = std.fmt.hexToBytes(out, text) catch return error.TestUnexpectedResult;
    return out;
}

const kdr_vectors = @embedFile("srtp_kdr_vectors.txt");

// Cross-check against `tools/srtp_kdr_vectors.js`. RFC 3711 appendix B.3 only
// has kdr = 0, so the non-zero cases have no official vector and this Node
// implementation of section 4.3.1 is the independent reference. The kdr = 0
// lines still reproduce the RFC values, which anchors the script.
test "key derivation with a non-zero rate matches Node vectors" {
    const gpa = std.testing.allocator;

    var master_key: [cipher_key_length]u8 = undefined;
    var master_salt: [salt_length]u8 = undefined;
    var gcm_master: GcmMasterKeys = undefined;
    var gcm256_master: GcmMasterKeys256 = undefined;

    var checked: usize = 0;
    var lines = std.mem.splitScalar(u8, kdr_vectors, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;

        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = fields.next() orelse continue;

        if (std.mem.eql(u8, kind, "master_key")) {
            _ = std.fmt.hexToBytes(&master_key, fields.next().?) catch return error.TestUnexpectedResult;
            continue;
        }
        if (std.mem.eql(u8, kind, "master_salt")) {
            _ = std.fmt.hexToBytes(&master_salt, fields.next().?) catch return error.TestUnexpectedResult;
            continue;
        }
        if (std.mem.eql(u8, kind, "gcm_master_key")) {
            _ = std.fmt.hexToBytes(&gcm_master.key, fields.next().?) catch return error.TestUnexpectedResult;
            continue;
        }
        if (std.mem.eql(u8, kind, "gcm_master_salt")) {
            _ = std.fmt.hexToBytes(&gcm_master.salt, fields.next().?) catch return error.TestUnexpectedResult;
            gcm256_master.salt = gcm_master.salt;
            continue;
        }
        if (std.mem.eql(u8, kind, "gcm256_master_key")) {
            _ = std.fmt.hexToBytes(&gcm256_master.key, fields.next().?) catch return error.TestUnexpectedResult;
            continue;
        }

        const kdr = std.fmt.parseInt(u32, fields.next() orelse return error.TestUnexpectedResult, 10) catch
            return error.TestUnexpectedResult;
        const index = std.fmt.parseInt(u48, fields.next() orelse return error.TestUnexpectedResult, 10) catch
            return error.TestUnexpectedResult;
        const label = std.fmt.parseInt(u8, fields.next() orelse return error.TestUnexpectedResult, 10) catch
            return error.TestUnexpectedResult;
        const expected = try decodeHexAlloc(gpa, fields.next() orelse return error.TestUnexpectedResult);
        defer gpa.free(expected);

        var actual: [32]u8 = undefined;
        if (std.mem.eql(u8, kind, "rtp") or std.mem.eql(u8, kind, "rtcp")) {
            deriveKeyForIndex(actual[0..expected.len], .{
                .key = master_key,
                .salt = master_salt,
            }, label, kdr, index);
        } else if (std.mem.eql(u8, kind, "gcm")) {
            deriveGcmKeyForIndex(gcm_key_length, actual[0..expected.len], gcm_master, label, kdr, index);
        } else if (std.mem.eql(u8, kind, "gcm256")) {
            deriveGcmKeyForIndex(gcm_key_length_256, actual[0..expected.len], gcm256_master, label, kdr, index);
        } else {
            return error.TestUnexpectedResult;
        }

        try std.testing.expectEqualSlices(u8, expected, actual[0..expected.len]);
        checked += 1;
    }

    try std.testing.expect(checked > 100);
}

test "schedule caches the active and previous derivation intervals" {
    const master = MasterKeys{
        .key = hexToArray(16, "E1F97A0D3E018BE0D64FA32C06DE4139"),
        .salt = hexToArray(14, "0EC675AD498AFEEBB6960B3AABE6"),
    };

    try std.testing.expectEqual(@as(u48, 0), rateIndex(0, 1234));
    try std.testing.expectEqual(@as(u48, 0), rateIndex(256, 255));
    try std.testing.expectEqual(@as(u48, 1), rateIndex(256, 256));
    try std.testing.expect(isValidKdr(0));
    try std.testing.expect(isValidKdr(256));
    try std.testing.expect(!isValidKdr(100));
    try std.testing.expect(!isValidKdr(1 << 25));

    const once = deriveSessionKeys(master);

    var schedule = KeySchedule{ .master = master, .kdr = 256 };
    try std.testing.expectEqualSlices(u8, &once.cipher_key, &schedule.keysFor(0).cipher_key);
    try std.testing.expectEqualSlices(u8, &once.cipher_key, &schedule.keysFor(255).cipher_key);
    try std.testing.expectEqual(@as(usize, 1), schedule.derivations);

    // A new interval derives once.
    const second = schedule.keysFor(256);
    try std.testing.expect(!std.mem.eql(u8, &once.cipher_key, &second.cipher_key));
    try std.testing.expectEqual(@as(usize, 2), schedule.derivations);

    // A late packet from the previous interval is a cache hit, not a new
    // derivation, and moving forward again is a hit too.
    _ = schedule.keysFor(255);
    _ = schedule.keysFor(300);
    try std.testing.expectEqual(@as(usize, 2), schedule.derivations);

    // The third interval evicts the first.
    _ = schedule.keysFor(512);
    try std.testing.expectEqual(@as(usize, 3), schedule.derivations);

    var srtcp_schedule = SrtcpKeySchedule{ .master = master, .kdr = 0 };
    const srtcp_keys = srtcp_schedule.keysFor(0);
    try std.testing.expectEqualSlices(u8, &srtcp_keys.cipher_key, &srtcp_schedule.keysFor(65535).cipher_key);
    try std.testing.expectEqual(@as(usize, 1), srtcp_schedule.derivations);
}

test "srtp protects across a rate boundary with the derived keys" {
    const gpa = std.testing.allocator;
    const master = MasterKeys{
        .key = hexToArray(16, "E1F97A0D3E018BE0D64FA32C06DE4139"),
        .salt = hexToArray(14, "0EC675AD498AFEEBB6960B3AABE6"),
    };
    var schedule = KeySchedule{ .master = master, .kdr = 256 };

    const packet = try rtp.build(gpa, .{ .sequence = 255, .ssrc = 0x0102_0304 }, "boundary");
    defer gpa.free(packet);

    const before = try protect(gpa, .{
        .keys = schedule.keysFor(255),
        .ssrc = 0x0102_0304,
    }, packet);
    defer gpa.free(before);

    const after = try protect(gpa, .{
        .keys = schedule.keysFor(256),
        .ssrc = 0x0102_0304,
    }, packet);
    defer gpa.free(after);

    // Same plaintext and header, different session keys: ciphertext and tag
    // must differ.
    try std.testing.expect(!std.mem.eql(u8, before[12..], after[12..]));

    // The old interval cannot decrypt the new packet.
    try std.testing.expectError(error.AuthenticationFailed, unprotect(gpa, .{
        .keys = deriveSessionKeysForIndex(master, 256, 0),
        .ssrc = 0x0102_0304,
    }, after));

    const plain = try unprotect(gpa, .{
        .keys = schedule.keysFor(256),
        .ssrc = 0x0102_0304,
    }, after);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, packet, plain);
}

test "srtp gcm matches RFC 7714 section 16.1" {
    const gpa = std.testing.allocator;
    const keys = GcmSessionKeys{
        .key = hexToArray(16, "000102030405060708090a0b0c0d0e0f"),
        .salt = hexToArray(12, "517569642070726f2071756f"),
    };
    const context = GcmContext{ .keys = keys, .ssrc = 0x5501_a0b2 };

    const packet = hexToArray(50, "8040f17b8041f8d35501a0b2" ++
        "47616c6c696120657374206f6d6e69732064697669736120696e207061727465732074726573");
    const expected = hexToArray(66, "8040f17b8041f8d35501a0b2" ++
        "f24de3a3fb34de6cacba861c9d7e4bcabe633bd50d294e6f42a5f47a51c7d19b36de3adf8833" ++
        "899d7f27beb16a9152cf765ee4390cce");

    const protected = try protectGcm(gpa, context, &packet);
    defer gpa.free(protected);
    try std.testing.expectEqualSlices(u8, &expected, protected);

    const plain = try unprotectGcm(gpa, context, protected);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, &packet, plain);

    // A single flipped ciphertext byte must fail authentication.
    const tampered = try gpa.dupe(u8, protected);
    defer gpa.free(tampered);
    tampered[13] ^= 0x01;
    try std.testing.expectError(error.AuthenticationFailed, unprotectGcm(gpa, context, tampered));
}

const rfc7714_rtcp = "81c8000d4d617273" ++
    "4e5450314e545032525450200000042a0000e9304c756e61" ++
    "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef";

const rfc7714_gcm_keys = GcmSessionKeys{
    .key = hexToArray(16, "000102030405060708090a0b0c0d0e0f"),
    .salt = hexToArray(12, "517569642070726f2071756f"),
};

test "srtcp gcm matches RFC 7714 section 17.1" {
    const gpa = std.testing.allocator;
    const packet = hexToArray(52, rfc7714_rtcp);
    const expected = hexToArray(72, "81c8000d4d617273" ++
        "63e94885dcdab67ca727d7662f6b7e997ff5c0f76c06f32dc676a5f1730d6fda4ce09b4686303ded0bb9275b" ++
        "c84aa45896cf4d2fc5abf87245d9eade" ++
        "800005d4");

    const protected = try protectRtcpGcm(gpa, rfc7714_gcm_keys, 0x5d4, true, &packet);
    defer gpa.free(protected);
    try std.testing.expectEqualSlices(u8, &expected, protected);

    var decoded = try unprotectRtcpGcm(gpa, rfc7714_gcm_keys, protected);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(u31, 0x5d4), decoded.index);
    try std.testing.expect(decoded.encrypted);
    try std.testing.expectEqualSlices(u8, &packet, decoded.packet);
}

test "srtcp gcm tagging only matches RFC 7714 section 17.3" {
    const gpa = std.testing.allocator;
    const packet = hexToArray(52, rfc7714_rtcp);
    const expected = hexToArray(72, rfc7714_rtcp ++
        "841dd9683dd78ec92ae58790125f62b3" ++
        "000005d4");

    const tagged = try protectRtcpGcm(gpa, rfc7714_gcm_keys, 0x5d4, false, &packet);
    defer gpa.free(tagged);
    try std.testing.expectEqualSlices(u8, &expected, tagged);

    var decoded = try unprotectRtcpGcm(gpa, rfc7714_gcm_keys, tagged);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(u31, 0x5d4), decoded.index);
    try std.testing.expect(!decoded.encrypted);
    try std.testing.expectEqualSlices(u8, &packet, decoded.packet);

    const tampered = try gpa.dupe(u8, tagged);
    defer gpa.free(tampered);
    tampered[10] ^= 0x01;
    try std.testing.expectError(error.AuthenticationFailed, unprotectRtcpGcm(gpa, rfc7714_gcm_keys, tampered));
}

test "gcm exporter splits 56 bytes in RFC 5764 order" {
    const master_secret: [48]u8 = @splat(0x5a);
    const client_random: [32]u8 = @splat(0x11);
    const server_random: [32]u8 = @splat(0x22);

    const keys = exportGcmMasterKeys(&master_secret, &client_random, &server_random);

    var seed: [64]u8 = undefined;
    @memcpy(seed[0..32], &client_random);
    @memcpy(seed[32..64], &server_random);
    var material: [2 * (gcm_key_length + gcm_salt_length)]u8 = undefined;
    dtls.prf(&material, &master_secret, "EXTRACTOR-dtls_srtp", &seed);

    try std.testing.expectEqualSlices(u8, material[0..16], &keys.client.key);
    try std.testing.expectEqualSlices(u8, material[16..32], &keys.server.key);
    try std.testing.expectEqualSlices(u8, material[32..44], &keys.client.salt);
    try std.testing.expectEqualSlices(u8, material[44..56], &keys.server.salt);
}

test "srtp gcm 256 matches RFC 7714 section 16.2" {
    const gpa = std.testing.allocator;
    const keys = GcmSessionKeys256{
        .key = hexToArray(32, "000102030405060708090a0b0c0d0e0f" ++
            "101112131415161718191a1b1c1d1e1f"),
        .salt = hexToArray(12, "517569642070726f2071756f"),
    };
    const context = GcmContext256{ .keys = keys, .ssrc = 0x5501_a0b2 };

    const packet = hexToArray(50, "8040f17b8041f8d35501a0b2" ++
        "47616c6c696120657374206f6d6e69732064697669736120696e207061727465732074726573");
    const expected = hexToArray(66, "8040f17b8041f8d35501a0b2" ++
        "32b1de78a822fe12ef9f78fa332e33aab18012389a58e2f3b50b2a0276ffae0f1ba63799b87b" ++
        "7aa3db36dfffd6b0f9bb7878d7a76c13");

    const protected = try protectGcm256(gpa, context, &packet);
    defer gpa.free(protected);
    try std.testing.expectEqualSlices(u8, &expected, protected);

    const plain = try unprotectGcm256(gpa, context, protected);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, &packet, plain);
}

test "srtcp gcm 256 matches RFC 7714 sections 17.2 and 17.4" {
    const gpa = std.testing.allocator;
    const keys = GcmSessionKeys256{
        .key = hexToArray(32, "000102030405060708090a0b0c0d0e0f" ++
            "101112131415161718191a1b1c1d1e1f"),
        .salt = hexToArray(12, "517569642070726f2071756f"),
    };
    const plaintext = hexToArray(52, rfc7714_rtcp);

    const protected = hexToArray(72, "81c8000d4d617273" ++
        "d50ae4d1f5ce5d304ba297e47d470c282c3ece5dbffe0a50a2eaa5c1110555be8415f658c61de0476f1b6fad" ++
        "1d1eb30c4446839f57ff6f6cb26ac3be" ++
        "800005d4");

    var decoded = try unprotectRtcpGcm256(gpa, keys, &protected);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(u31, 0x5d4), decoded.index);
    try std.testing.expect(decoded.encrypted);
    try std.testing.expectEqualSlices(u8, &plaintext, decoded.packet);

    const built = try protectRtcpGcm256(gpa, keys, 0x5d4, true, &plaintext);
    defer gpa.free(built);
    try std.testing.expectEqualSlices(u8, &protected, built);

    // E=0 tagging only, RFC 7714 section 17.4.
    const tagged = hexToArray(72, rfc7714_rtcp ++
        "91db4afbfeee5a978fab4393ed2615fe" ++
        "000005d4");

    var clear = try unprotectRtcpGcm256(gpa, keys, &tagged);
    defer clear.deinit(gpa);
    try std.testing.expect(!clear.encrypted);
    try std.testing.expectEqualSlices(u8, &plaintext, clear.packet);

    const tagged_built = try protectRtcpGcm256(gpa, keys, 0x5d4, false, &plaintext);
    defer gpa.free(tagged_built);
    try std.testing.expectEqualSlices(u8, &tagged, tagged_built);
}

test "gcm srtcp keys are distinct from srtp keys" {
    const master = GcmMasterKeys{
        .key = hexToArray(16, "000102030405060708090a0b0c0d0e0f"),
        .salt = hexToArray(12, "517569642070726f2071756f"),
    };
    const rtp_keys = deriveGcmSessionKeys(master);
    const rtcp_keys = deriveGcmSrtcpSessionKeys(master);

    try std.testing.expect(!std.mem.eql(u8, &rtp_keys.key, &rtcp_keys.key));
    try std.testing.expect(!std.mem.eql(u8, &rtp_keys.salt, &rtcp_keys.salt));
}

test "gcm puts the MKI after the tag for SRTP and SRTCP" {
    const gpa = std.testing.allocator;
    const mki = [_]u8{ 0x01, 0x02, 0x03, 0x04 };
    const master = GcmMasterKeys{
        .key = hexToArray(16, "000102030405060708090a0b0c0d0e0f"),
        .salt = hexToArray(12, "517569642070726f2071756f"),
    };
    const srtp_keys = deriveGcmSessionKeys(master);
    const srtcp_keys = deriveGcmSrtcpSessionKeys(master);

    const packet = try rtp.build(gpa, .{
        .payload_type = 64,
        .sequence = 0xf17b,
        .ssrc = 0x5501a0b2,
    }, "Gallia est omnis");
    defer gpa.free(packet);

    const context = GcmContext{ .keys = srtp_keys, .ssrc = 0x5501a0b2, .mki = &mki };
    const protected = try protectGcm(gpa, context, packet);
    defer gpa.free(protected);

    // RFC 7714 section 8.2: [RTP | cipher | AEAD tag | MKI].
    try std.testing.expectEqual(packet.len + gcm_tag_length + mki.len, protected.len);
    try std.testing.expectEqualSlices(u8, &mki, protected[protected.len - mki.len ..]);

    const plain = try unprotectGcm(gpa, context, protected);
    defer gpa.free(plain);
    try std.testing.expectEqualSlices(u8, packet, plain);

    const wrong_mki = try gpa.dupe(u8, protected);
    defer gpa.free(wrong_mki);
    wrong_mki[wrong_mki.len - 1] ^= 0x01;
    try std.testing.expectError(error.MkiMismatch, unprotectGcm(gpa, context, wrong_mki));

    const no_mki = GcmContext{ .keys = srtp_keys, .ssrc = context.ssrc };
    try std.testing.expectError(error.AuthenticationFailed, unprotectGcm(gpa, no_mki, protected));

    // SRTCP: [RTCP | cipher | tag | E||index | MKI].
    const report = try rtcp.buildReceiverReport(gpa, .{ .reporter_ssrc = 0x4d617273 });
    defer gpa.free(report);

    const control = try protectRtcpGcmWithMki(gpa, srtcp_keys, 0x5d4, true, report, &mki);
    defer gpa.free(control);
    try std.testing.expectEqual(report.len + gcm_tag_length + 4 + mki.len, control.len);
    try std.testing.expectEqualSlices(u8, &mki, control[control.len - mki.len ..]);

    const field = std.mem.readInt(u32, control[control.len - mki.len - 4 ..][0..4], .big);
    try std.testing.expect((field & 0x8000_0000) != 0);
    try std.testing.expectEqual(@as(u31, 0x5d4), @as(u31, @truncate(field)));

    var decoded = try unprotectRtcpGcmWithMki(gpa, srtcp_keys, control, &mki);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(u31, 0x5d4), decoded.index);
    try std.testing.expectEqualSlices(u8, report, decoded.packet);

    try std.testing.expectError(
        error.MkiMismatch,
        unprotectRtcpGcmWithMki(gpa, srtcp_keys, control, &[_]u8{ 0xde, 0xad, 0xbe, 0xef }),
    );
}
