//! Minimal X.509 DER support for DTLS: parse P-256 certificates, build them,
//! and validate a short chain against a trust store.
//!
//! Scope:
//!   - Certificate / TBSCertificate DER framing (definite lengths only);
//!   - SubjectPublicKeyInfo with `id-ecPublicKey` + `prime256v1`;
//!   - issuer/subject CN, serial, validity, `basicConstraints`
//!     (`cA` + `pathLenConstraint`), `keyUsage` and `subjectAltName`;
//!   - ECDSA-with-SHA256 signature verification, self-signed or issued;
//!   - leaf-to-root chain walking with validity, CA, key usage, path length,
//!     name and signature checks;
//!   - direct/indirect and delta certificate revocation lists: CRLNumber,
//!     BaseCRLNumber, IssuingDistributionPoint, CertificateIssuer, reasonCode;
//!   - basic OCSP responses: CertID, status, freshness, issuer signature.
//!
//! Name constraints support dNSName, URI host and iPAddress subtrees. Other
//! curves, signature algorithms, directoryName constraints, delegated OCSP
//! responder authorization and OCSP nonce processing are not implemented. The
//! issuer/subject name chain is still compared by common name, not by full DER
//! Name equality.

const std = @import("std");

const EcdsaPublicKey = std.crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey;
const EcdsaSignature = std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature;
pub const EcdsaKeyPair = std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair;

pub const Error = error{
    Truncated,
    InvalidTag,
    InvalidLength,
    UnsupportedAlgorithm,
    InvalidCertificate,
} || std.mem.Allocator.Error;

const oid_common_name = [_]u8{ 0x55, 0x04, 0x03 }; // 2.5.4.3
const oid_ecdsa_sha256 = [_]u8{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02 }; // 1.2.840.10045.4.3.2
const oid_ec_public_key = [_]u8{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01 }; // 1.2.840.10045.2.1
const oid_prime256v1 = [_]u8{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07 }; // 1.2.840.10045.3.1.7
const oid_basic_constraints = [_]u8{ 0x55, 0x1D, 0x13 }; // 2.5.29.19
const oid_key_usage = [_]u8{ 0x55, 0x1D, 0x0F }; // 2.5.29.15
const oid_subject_alt_name = [_]u8{ 0x55, 0x1D, 0x11 }; // 2.5.29.17
const oid_name_constraints = [_]u8{ 0x55, 0x1D, 0x1E }; // 2.5.29.30
const oid_sha1 = [_]u8{ 0x2B, 0x0E, 0x03, 0x02, 0x1A }; // 1.3.14.3.2.26
const oid_sha256 = [_]u8{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01 }; // 2.16.840.1.101.3.4.2.1
const oid_ocsp_basic = [_]u8{ 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x01 }; // 1.3.6.1.5.5.7.48.1.1
const oid_crl_number = [_]u8{ 0x55, 0x1D, 0x14 }; // 2.5.29.20
const oid_crl_reason = [_]u8{ 0x55, 0x1D, 0x15 }; // 2.5.29.21
const oid_delta_crl_indicator = [_]u8{ 0x55, 0x1D, 0x1B }; // 2.5.29.27
const oid_issuing_distribution_point = [_]u8{ 0x55, 0x1D, 0x1C }; // 2.5.29.28
const oid_certificate_issuer = [_]u8{ 0x55, 0x1D, 0x1D }; // 2.5.29.29

const sha1_alg_der = [_]u8{
    0x30, 0x09, 0x06, 0x05, 0x2B, 0x0E, 0x03, 0x02, 0x1A, 0x05, 0x00,
};
const sha256_alg_der = [_]u8{
    0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00,
};

const sig_alg_der = [_]u8{
    0x30, 0x0A, // SEQUENCE, 10 bytes
    0x06, 0x08,
    0x2A, 0x86,
    0x48, 0xCE,
    0x3D, 0x04,
    0x03, 0x02,
};

pub const Validity = struct {
    /// Unix seconds, inclusive on both ends.
    not_before: i64,
    not_after: i64,

    pub fn contains(self: Validity, unix_seconds: i64) bool {
        return unix_seconds >= self.not_before and unix_seconds <= self.not_after;
    }
};

/// `keyUsage` bits (RFC 5280 section 4.2.1.3), MSB-first in the BIT STRING.
pub const KeyUsage = struct {
    pub const digital_signature: u16 = 1 << 0;
    pub const non_repudiation: u16 = 1 << 1;
    pub const key_encipherment: u16 = 1 << 2;
    pub const data_encipherment: u16 = 1 << 3;
    pub const key_agreement: u16 = 1 << 4;
    pub const key_cert_sign: u16 = 1 << 5;
    pub const crl_sign: u16 = 1 << 6;
    pub const encipher_only: u16 = 1 << 7;
    pub const decipher_only: u16 = 1 << 8;
};

/// Borrowed `GeneralSubtrees` content from a nameConstraints extension.
pub const NameConstraints = struct {
    /// Concatenated `GeneralSubtree` SEQUENCEs; empty when the field is absent.
    permitted_subtrees: []const u8 = &.{},
    /// Concatenated `GeneralSubtree` SEQUENCEs; empty when the field is absent.
    excluded_subtrees: []const u8 = &.{},
};

pub const Certificate = struct {
    /// Exact DER bytes of TBSCertificate, including its tag and length. This is
    /// what the signature covers.
    tbs: []const u8,
    /// DER-encoded ECDSA signature (no BIT STRING wrapper).
    signature: []const u8,
    public_key: EcdsaPublicKey,
    /// Subject CN, empty when the subject has no CN attribute.
    common_name: []const u8,
    /// Issuer CN, empty when the issuer has no CN attribute.
    issuer_common_name: []const u8,
    /// Full DER issuer Name TLV, borrowed from the certificate input.
    issuer_name: []const u8,
    /// Full DER subject Name TLV, borrowed from the certificate input.
    subject_name: []const u8,
    /// SubjectPublicKey BIT STRING contents without the unused-bits octet.
    public_key_bits: []const u8,
    /// DER INTEGER value of the serial number (no tag or length).
    serial: []const u8,
    validity: Validity,
    /// `basicConstraints.cA`; false when the extension is absent.
    is_ca: bool,
    /// `basicConstraints.pathLenConstraint`; null when absent.
    path_len: ?u8,
    /// `keyUsage` bits; null when the extension is absent.
    key_usage: ?u16,
    /// Content of the `subjectAltName` SEQUENCE (GeneralName TLVs); empty when
    /// the extension is absent.
    subject_alt_names: []const u8,
    /// Borrowed nameConstraints extension; null when absent.
    name_constraints: ?NameConstraints = null,

    /// Verifies the self-signature (issuer and subject are the same entity).
    pub fn verify(self: Certificate) bool {
        return self.verifySignedBy(self);
    }

    /// Verifies the ECDSA-SHA256 signature over `self.tbs` with `issuer`'s key.
    /// Validity and names are *not* checked here.
    pub fn verifySignedBy(self: Certificate, issuer: Certificate) bool {
        const signature = EcdsaSignature.fromDer(self.signature) catch return false;
        signature.verify(self.tbs, issuer.public_key) catch return false;
        return true;
    }

    pub fn validAt(self: Certificate, unix_seconds: i64) bool {
        return self.validity.contains(unix_seconds);
    }

    pub fn allows(self: Certificate, usage_bit: u16) bool {
        const usage = self.key_usage orelse return true;
        return (usage & usage_bit) != 0;
    }

    /// Matches `host` against the dNSName and iPAddress subjectAltName entries.
    /// A leading `*.` matches exactly one DNS label. IPv4 and IPv6 literals
    /// match only iPAddress entries, never dNSName entries.
    pub fn matchesHost(self: Certificate, host: []const u8) bool {
        const parsed_ip = parseIpHost(host);
        var index: usize = 0;
        while (index < self.subject_alt_names.len) {
            const name = next(self.subject_alt_names, &index) catch return false;
            switch (name.tag) {
                0x82 => if (parsed_ip == null and dnsNameMatches(name.value, host)) return true,
                0x87 => if (parsed_ip) |ip| {
                    if (ipAddressMatches(name.value, ip)) return true;
                },
                else => {},
            }
        }
        return false;
    }
};

const Tlv = struct {
    tag: u8,
    value: []const u8,
    /// Tag, length and value.
    raw: []const u8,
};

fn next(data: []const u8, index: *usize) Error!Tlv {
    if (index.* + 2 > data.len) return error.Truncated;

    const tag = data[index.*];
    const first = data[index.* + 1];
    var header: usize = 2;
    var length: usize = 0;

    if (first < 0x80) {
        length = first;
    } else {
        const count = first & 0x7f;
        if (count == 0 or count > 3) return error.InvalidLength; // DER: no indefinite form
        if (index.* + 2 + count > data.len) return error.Truncated;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            length = (length << 8) | data[index.* + 2 + i];
        }
        header += count;
    }

    if (index.* + header + length > data.len) return error.Truncated;
    const start = index.*;
    const value = data[start + header ..][0..length];
    index.* = start + header + length;
    return .{ .tag = tag, .value = value, .raw = data[start..index.*] };
}

pub fn parse(der: []const u8) Error!Certificate {
    var outer_index: usize = 0;
    const outer = try next(der, &outer_index);
    if (outer.tag != 0x30) return error.InvalidTag;
    if (outer_index != der.len) return error.InvalidLength;

    var index: usize = 0;
    const tbs = try next(outer.value, &index);
    if (tbs.tag != 0x30) return error.InvalidTag;
    const signature_algorithm = try next(outer.value, &index);
    if (signature_algorithm.tag != 0x30) return error.InvalidTag;
    const signature_bits = try next(outer.value, &index);
    if (signature_bits.tag != 0x03) return error.InvalidTag;
    if (index != outer.value.len) return error.InvalidLength;

    if (!isSingleOid(signature_algorithm.value, &oid_ecdsa_sha256)) {
        return error.UnsupportedAlgorithm;
    }
    if (signature_bits.value.len < 2 or signature_bits.value[0] != 0) {
        return error.InvalidCertificate;
    }
    const signature = signature_bits.value[1..];

    // TBSCertificate: [0] version, serial, signature, issuer, validity,
    // subject, subjectPublicKeyInfo. Unique IDs and extensions are ignored.
    var tbs_index: usize = 0;
    if (tbs.value.len != 0 and tbs.value[0] == 0xA0) {
        _ = try next(tbs.value, &tbs_index);
    }
    const serial = try next(tbs.value, &tbs_index);
    if (serial.tag != 0x02) return error.InvalidTag;
    const inner_algorithm = try next(tbs.value, &tbs_index);
    if (inner_algorithm.tag != 0x30) return error.InvalidTag;
    const issuer = try next(tbs.value, &tbs_index);
    if (issuer.tag != 0x30) return error.InvalidTag;
    const validity = try next(tbs.value, &tbs_index);
    if (validity.tag != 0x30) return error.InvalidTag;
    const subject = try next(tbs.value, &tbs_index);
    if (subject.tag != 0x30) return error.InvalidTag;
    const spki = try next(tbs.value, &tbs_index);
    if (spki.tag != 0x30) return error.InvalidTag;

    const common_name = try findCommonName(subject.value);
    const issuer_common_name = try findCommonName(issuer.value);

    var validity_index: usize = 0;
    const not_before_tlv = try next(validity.value, &validity_index);
    const not_after_tlv = try next(validity.value, &validity_index);
    if (validity_index != validity.value.len) return error.InvalidLength;
    const parsed_validity = Validity{
        .not_before = try parseTime(not_before_tlv.tag, not_before_tlv.value),
        .not_after = try parseTime(not_after_tlv.tag, not_after_tlv.value),
    };

    var spki_index: usize = 0;
    const algorithm = try next(spki.value, &spki_index);
    if (algorithm.tag != 0x30) return error.InvalidTag;
    const key_bits = try next(spki.value, &spki_index);
    if (key_bits.tag != 0x03) return error.InvalidTag;
    if (key_bits.value.len < 2 or key_bits.value[0] != 0) {
        return error.InvalidCertificate;
    }
    if (!isEcP256(algorithm.value)) return error.UnsupportedAlgorithm;

    const public_key = EcdsaPublicKey.fromSec1(key_bits.value[1..]) catch {
        return error.InvalidCertificate;
    };

    // Optional trailing fields: issuerUniqueID [1], subjectUniqueID [2] and
    // extensions [3] EXPLICIT { SEQUENCE OF Extension }.
    var extensions: []const u8 = &.{};
    while (tbs_index < tbs.value.len) {
        const field = try next(tbs.value, &tbs_index);
        switch (field.tag) {
            0x81, 0x82 => {},
            0xA3 => {
                var field_index: usize = 0;
                const sequence = try next(field.value, &field_index);
                if (sequence.tag != 0x30 or field_index != field.value.len) {
                    return error.InvalidCertificate;
                }
                extensions = sequence.value;
            },
            else => return error.InvalidCertificate,
        }
    }
    const parsed_extensions = try parseExtensions(extensions);
    if (parsed_extensions.name_constraints != null and !parsed_extensions.is_ca) {
        return error.InvalidCertificate;
    }

    return .{
        .tbs = tbs.raw,
        .signature = signature,
        .public_key = public_key,
        .common_name = common_name,
        .issuer_common_name = issuer_common_name,
        .issuer_name = issuer.raw,
        .subject_name = subject.raw,
        .public_key_bits = key_bits.value[1..],
        .serial = serial.value,
        .validity = parsed_validity,
        .is_ca = parsed_extensions.is_ca,
        .path_len = parsed_extensions.path_len,
        .key_usage = parsed_extensions.key_usage,
        .subject_alt_names = parsed_extensions.subject_alt_names,
        .name_constraints = parsed_extensions.name_constraints,
    };
}

fn isSingleOid(sequence: []const u8, expected: []const u8) bool {
    var index: usize = 0;
    const oid = next(sequence, &index) catch return false;
    if (oid.tag != 0x06 or index != sequence.len) return false;
    return std.mem.eql(u8, oid.value, expected);
}

fn isEcP256(sequence: []const u8) bool {
    var index: usize = 0;
    const curve_oid = next(sequence, &index) catch return false;
    if (curve_oid.tag != 0x06) return false;
    const named_curve = next(sequence, &index) catch return false;
    if (named_curve.tag != 0x06 or index != sequence.len) return false;
    return std.mem.eql(u8, curve_oid.value, &oid_ec_public_key) and
        std.mem.eql(u8, named_curve.value, &oid_prime256v1);
}

fn findCommonName(name: []const u8) Error![]const u8 {
    var index: usize = 0;
    while (index < name.len) {
        const rdn = try next(name, &index);
        if (rdn.tag != 0x31) return error.InvalidTag;

        var rdn_index: usize = 0;
        while (rdn_index < rdn.value.len) {
            const atv = try next(rdn.value, &rdn_index);
            if (atv.tag != 0x30) return error.InvalidTag;

            var atv_index: usize = 0;
            const oid = try next(atv.value, &atv_index);
            if (oid.tag != 0x06) return error.InvalidTag;
            const value = try next(atv.value, &atv_index);
            if (std.mem.eql(u8, oid.value, &oid_common_name)) return value.value;
        }
    }
    // A CN is not mandatory in X.509; callers treat an empty string as absent.
    return &.{};
}

/// Parses a UTCTime (`YYMMDDHHMMSSZ`, tag 0x17) or GeneralizedTime
/// (`YYYYMMDDHHMMSSZ`, tag 0x18) value into Unix seconds.
pub fn parseTime(tag: u8, value: []const u8) Error!i64 {
    var year: i64 = 0;
    var rest: []const u8 = undefined;
    if (tag == 0x17) {
        if (value.len != 13) return error.InvalidCertificate;
        const two_digit = try parseDigits(value[0..2]);
        year = if (two_digit >= 50) 1900 + two_digit else 2000 + two_digit;
        rest = value[2..];
    } else if (tag == 0x18) {
        if (value.len != 15) return error.InvalidCertificate;
        year = try parseDigits(value[0..4]);
        rest = value[4..];
    } else {
        return error.InvalidCertificate;
    }

    if (rest.len != 11 or rest[10] != 'Z') return error.InvalidCertificate;
    const month = try parseDigits(rest[0..2]);
    const day = try parseDigits(rest[2..4]);
    const hour = try parseDigits(rest[4..6]);
    const minute = try parseDigits(rest[6..8]);
    const second = try parseDigits(rest[8..10]);
    if (month < 1 or month > 12 or day < 1 or day > 31) return error.InvalidCertificate;
    if (hour > 23 or minute > 59 or second > 60) return error.InvalidCertificate;

    return daysFromCivil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second;
}

fn parseDigits(text: []const u8) Error!i64 {
    var value: i64 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.InvalidCertificate;
        value = value * 10 + (byte - '0');
    }
    return value;
}

/// Days since 1970-01-01, after Howard Hinnant's `days_from_civil`.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const adjusted_year = year - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(adjusted_year, 400);
    const year_of_era = adjusted_year - era * 400;
    const shifted_month = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * shifted_month + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

const ParsedExtensions = struct {
    is_ca: bool = false,
    path_len: ?u8 = null,
    key_usage: ?u16 = null,
    subject_alt_names: []const u8 = &.{},
    name_constraints: ?NameConstraints = null,
};

fn parseExtensions(extensions: []const u8) Error!ParsedExtensions {
    var parsed = ParsedExtensions{};
    var index: usize = 0;
    while (index < extensions.len) {
        const extension = try next(extensions, &index);
        if (extension.tag != 0x30) return error.InvalidTag;

        var extension_index: usize = 0;
        const oid = try next(extension.value, &extension_index);
        if (oid.tag != 0x06) return error.InvalidTag;
        var value = try next(extension.value, &extension_index);
        var critical = false;
        if (value.tag == 0x01) {
            if (value.value.len != 1) return error.InvalidCertificate;
            critical = value.value[0] != 0;
            value = try next(extension.value, &extension_index); // critical
        }
        if (value.tag != 0x04) return error.InvalidTag;
        if (extension_index != extension.value.len) return error.InvalidLength;

        var recognized = true;
        if (std.mem.eql(u8, oid.value, &oid_basic_constraints)) {
            const constraints = try parseBasicConstraints(value.value);
            parsed.is_ca = constraints.is_ca;
            parsed.path_len = constraints.path_len;
        } else if (std.mem.eql(u8, oid.value, &oid_key_usage)) {
            parsed.key_usage = try parseKeyUsage(value.value);
        } else if (std.mem.eql(u8, oid.value, &oid_subject_alt_name)) {
            var alt_index: usize = 0;
            const sequence = try next(value.value, &alt_index);
            if (sequence.tag != 0x30 or alt_index != value.value.len) {
                return error.InvalidCertificate;
            }
            if (sequence.value.len == 0) return error.InvalidCertificate;
            try validateGeneralNames(sequence.value);
            parsed.subject_alt_names = sequence.value;
        } else if (std.mem.eql(u8, oid.value, &oid_name_constraints)) {
            if (!critical) return error.InvalidCertificate;
            if (parsed.name_constraints != null) return error.InvalidCertificate;
            parsed.name_constraints = try parseNameConstraints(value.value);
        } else {
            recognized = false;
        }
        if (critical and !recognized) return error.UnsupportedAlgorithm;
    }
    return parsed;
}

fn validateGeneralNames(value: []const u8) Error!void {
    var index: usize = 0;
    while (index < value.len) {
        const name = try next(value, &index);
        switch (name.tag) {
            0x82, 0x86 => if (name.value.len == 0) return error.InvalidCertificate,
            0x87 => if (name.value.len != 4 and name.value.len != 16) {
                return error.InvalidCertificate;
            },
            else => {},
        }
    }
}

fn parseNameConstraints(value: []const u8) Error!NameConstraints {
    var value_index: usize = 0;
    const sequence = try next(value, &value_index);
    if (sequence.tag != 0x30 or value_index != value.len) {
        return error.InvalidCertificate;
    }

    var constraints = NameConstraints{};
    var index: usize = 0;
    while (index < sequence.value.len) {
        const field = try next(sequence.value, &index);
        switch (field.tag) {
            0xA0 => {
                if (constraints.permitted_subtrees.len != 0) return error.InvalidCertificate;
                try validateGeneralSubtrees(field.value);
                constraints.permitted_subtrees = field.value;
            },
            0xA1 => {
                if (constraints.excluded_subtrees.len != 0) return error.InvalidCertificate;
                try validateGeneralSubtrees(field.value);
                constraints.excluded_subtrees = field.value;
            },
            else => return error.InvalidCertificate,
        }
    }
    if (constraints.permitted_subtrees.len == 0 and constraints.excluded_subtrees.len == 0) {
        return error.InvalidCertificate;
    }
    return constraints;
}

fn validateGeneralSubtrees(value: []const u8) Error!void {
    if (value.len == 0) return error.InvalidCertificate;
    var index: usize = 0;
    while (index < value.len) {
        const subtree = try next(value, &index);
        if (subtree.tag != 0x30) return error.InvalidCertificate;

        var subtree_index: usize = 0;
        const base = try next(subtree.value, &subtree_index);
        switch (base.tag) {
            0x82, 0x86 => if (base.value.len == 0) return error.InvalidCertificate,
            0x87 => if (base.value.len != 8 and base.value.len != 32) {
                return error.InvalidCertificate;
            },
            else => return error.UnsupportedAlgorithm,
        }

        while (subtree_index < subtree.value.len) {
            const field = try next(subtree.value, &subtree_index);
            switch (field.tag) {
                0x80 => {
                    if (field.value.len != 1 or field.value[0] != 0) {
                        return error.UnsupportedAlgorithm;
                    }
                },
                0x81 => return error.UnsupportedAlgorithm,
                else => return error.InvalidCertificate,
            }
        }
    }
}

const ConstraintKind = enum {
    dns,
    uri,
    ipv4,
    ipv6,
};

fn enforceNameConstraints(constraints: NameConstraints, certificate: Certificate) ChainError!void {
    var index: usize = 0;
    while (index < certificate.subject_alt_names.len) {
        const name = try next(certificate.subject_alt_names, &index);
        switch (name.tag) {
            0x82 => try enforceConstraint(
                constraints,
                .dns,
                name.value,
            ),
            0x86 => {
                const host = uriHost(name.value) orelse return error.NameConstraintsViolation;
                try enforceConstraint(constraints, .uri, host);
            },
            0x87 => switch (name.value.len) {
                4 => try enforceConstraint(constraints, .ipv4, name.value),
                16 => try enforceConstraint(constraints, .ipv6, name.value),
                else => return error.InvalidCertificate,
            },
            else => {},
        }
    }
}

fn enforceConstraint(
    constraints: NameConstraints,
    kind: ConstraintKind,
    name: []const u8,
) ChainError!void {
    if (try matchesConstraintList(constraints.excluded_subtrees, kind, name)) {
        return error.NameConstraintsViolation;
    }
    if (constraints.permitted_subtrees.len != 0 and
        !try matchesConstraintList(constraints.permitted_subtrees, kind, name))
    {
        return error.NameConstraintsViolation;
    }
}

fn matchesConstraintList(
    subtrees: []const u8,
    kind: ConstraintKind,
    name: []const u8,
) ChainError!bool {
    var index: usize = 0;
    while (index < subtrees.len) {
        const subtree = try next(subtrees, &index);
        if (subtree.tag != 0x30) return error.InvalidCertificate;
        var subtree_index: usize = 0;
        const base = try next(subtree.value, &subtree_index);
        switch (kind) {
            .dns => if (base.tag == 0x82 and hostConstraintMatches(base.value, name, true)) {
                return true;
            },
            .uri => if (base.tag == 0x86 and hostConstraintMatches(base.value, name, false)) {
                return true;
            },
            .ipv4 => if (base.tag == 0x87 and
                base.value.len == 8 and
                ipConstraintMatches(name, base.value))
            {
                return true;
            },
            .ipv6 => if (base.tag == 0x87 and
                base.value.len == 32 and
                ipConstraintMatches(name, base.value))
            {
                return true;
            },
        }
    }
    return false;
}

fn hostConstraintMatches(constraint: []const u8, host: []const u8, allow_subdomains: bool) bool {
    if (constraint.len == 0 or host.len == 0) return false;
    if (constraint[0] == '.') {
        if (host.len <= constraint.len) return false;
        return std.ascii.endsWithIgnoreCase(host, constraint);
    }
    if (std.ascii.eqlIgnoreCase(constraint, host)) return true;
    if (!allow_subdomains or host.len <= constraint.len) return false;
    return host[host.len - constraint.len - 1] == '.' and
        std.ascii.endsWithIgnoreCase(host, constraint);
}

/// Extracts a DNS host from an absolute URI with an authority component.
/// URI name constraints are defined only for DNS hosts; IP literals are
/// rejected as required by RFC 5280 section 4.2.1.10.
fn uriHost(uri: []const u8) ?[]const u8 {
    const separator = std.mem.indexOf(u8, uri, "://") orelse return null;
    if (separator == 0) return null;
    const rest = uri[separator + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var host = rest[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    if (host.len == 0 or host[0] == '[') return null;
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| host = host[0..colon];
    if (host.len == 0 or parseIpHost(host) != null) return null;
    return host;
}

fn ipConstraintMatches(name: []const u8, constraint: []const u8) bool {
    const address_length = constraint.len / 2;
    if (name.len != address_length) return false;
    for (0..address_length) |index| {
        const mask = constraint[address_length + index];
        if ((name[index] & mask) != (constraint[index] & mask)) return false;
    }
    return true;
}

const BasicConstraints = struct {
    is_ca: bool,
    path_len: ?u8,
};

fn parseBasicConstraints(value: []const u8) Error!BasicConstraints {
    var index: usize = 0;
    const sequence = try next(value, &index);
    if (sequence.tag != 0x30 or index != value.len) return error.InvalidCertificate;

    var sequence_index: usize = 0;
    var is_ca = false;
    if (sequence_index < sequence.value.len) {
        const first = try next(sequence.value, &sequence_index);
        if (first.tag != 0x01 or first.value.len != 1) return error.InvalidCertificate;
        is_ca = first.value[0] != 0;
    }

    var path_len: ?u8 = null;
    if (sequence_index < sequence.value.len) {
        const integer = try next(sequence.value, &sequence_index);
        if (integer.tag != 0x02 or integer.value.len == 0 or integer.value.len > 1) {
            return error.InvalidCertificate;
        }
        path_len = integer.value[0];
        // pathLenConstraint is only meaningful for a CA.
        if (!is_ca) return error.InvalidCertificate;
    }
    if (sequence_index != sequence.value.len) return error.InvalidCertificate;
    return .{ .is_ca = is_ca, .path_len = path_len };
}

fn parseKeyUsage(value: []const u8) Error!u16 {
    var index: usize = 0;
    const bits = try next(value, &index);
    if (bits.tag != 0x03 or bits.value.len < 2 or index != value.len) {
        return error.InvalidCertificate;
    }
    if (bits.value[0] > 7) return error.InvalidCertificate;

    var usage: u16 = 0;
    for (bits.value[1..], 0..) |byte, byte_index| {
        for (0..8) |offset| {
            if ((byte & (@as(u8, 0x80) >> @intCast(offset))) == 0) continue;
            const position = byte_index * 8 + offset;
            if (position < 16) usage |= @as(u16, 1) << @intCast(position);
        }
    }
    return usage;
}

fn dnsNameMatches(pattern: []const u8, host: []const u8) bool {
    if (pattern.len == 0 or host.len == 0) return false;
    if (pattern[0] == '*') {
        if (pattern.len < 3 or pattern[1] != '.') return false;
        const suffix = pattern[1..]; // ".example.com"
        if (host.len <= suffix.len) return false;
        if (!std.ascii.endsWithIgnoreCase(host, suffix)) return false;
        // The wildcard covers exactly one label.
        return std.mem.indexOfScalar(u8, host[0 .. host.len - suffix.len], '.') == null;
    }
    return std.ascii.eqlIgnoreCase(pattern, host);
}

fn parseIpHost(host: []const u8) ?std.Io.net.IpAddress {
    if (host.len == 0) return null;
    var literal = host;
    if (literal[0] == '[') {
        if (literal.len < 3 or literal[literal.len - 1] != ']') return null;
        literal = literal[1 .. literal.len - 1];
    }
    return std.Io.net.IpAddress.parse(literal, 0) catch null;
}

fn ipAddressMatches(bytes: []const u8, address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |ipv4| bytes.len == 4 and std.mem.eql(u8, bytes, &ipv4.bytes),
        .ip6 => |ipv6| bytes.len == 16 and std.mem.eql(u8, bytes, &ipv6.bytes),
    };
}

/// Errors raised by `validateChain` and the revocation helpers.
pub const ChainError = Error || error{
    EmptyChain,
    NotACertificateAuthority,
    NameMismatch,
    NotYetValid,
    Expired,
    UntrustedRoot,
    BadSignature,
    KeyUsageViolation,
    PathLengthExceeded,
    NameConstraintsViolation,
    Revoked,
    CrlExpired,
    CrlNameMismatch,
    CrlScopeMismatch,
    CrlNumberMismatch,
    DeltaCrlRequiresBase,
};

/// Validates `chain[0]` (the leaf) against `roots`, at Unix time `now`.
///
/// The chain is ordered leaf to root. Every element must be valid; every
/// issuer above the leaf must assert `basicConstraints.cA` and, when
/// `keyUsage` is present, `keyCertSign`; `pathLenConstraint` must allow the
/// number of CAs below it; issuer and subject common names must line up; each
/// signature must verify. A leaf that carries `keyUsage` must allow
/// `digitalSignature`, because DTLS uses the leaf key to sign
/// ServerKeyExchange or CertificateVerify. The top of the chain must either be
/// a byte-identical trusted root or be signed by one.
pub fn validateChain(
    chain: []const Certificate,
    roots: []const Certificate,
    now: i64,
) ChainError!void {
    if (chain.len == 0) return error.EmptyChain;

    for (chain) |certificate| {
        if (now < certificate.validity.not_before) return error.NotYetValid;
        if (now > certificate.validity.not_after) return error.Expired;
    }

    var index: usize = 0;
    while (index + 1 < chain.len) : (index += 1) {
        const leaf = chain[index];
        const issuer = chain[index + 1];
        if (!issuer.is_ca) return error.NotACertificateAuthority;
        if (!issuer.allows(KeyUsage.key_cert_sign)) return error.KeyUsageViolation;
        if (issuer.path_len) |limit| {
            // Intermediates are the CA certificates strictly between the leaf
            // and this issuer, i.e. chain positions 1..index-1.
            const intermediates = index;
            if (intermediates > limit) return error.PathLengthExceeded;
        }
        if (!std.mem.eql(u8, leaf.issuer_common_name, issuer.common_name)) {
            return error.NameMismatch;
        }
        if (!leaf.verifySignedBy(issuer)) return error.BadSignature;
        if (issuer.name_constraints) |constraints| {
            for (chain[0 .. index + 1]) |subject| {
                try enforceNameConstraints(constraints, subject);
            }
        }
    }

    if (!chain[0].allows(KeyUsage.digital_signature)) return error.KeyUsageViolation;

    const top = chain[chain.len - 1];
    for (roots) |root| {
        if (std.mem.eql(u8, top.tbs, root.tbs)) return;
        if (root.is_ca and
            root.allows(KeyUsage.key_cert_sign) and
            std.mem.eql(u8, top.issuer_common_name, root.common_name) and
            top.verifySignedBy(root))
        {
            if (root.name_constraints) |constraints| {
                for (chain) |subject| {
                    try enforceNameConstraints(constraints, subject);
                }
            }
            return;
        }
    }
    return error.UntrustedRoot;
}

// ---------------------------------------------------------------------------
// Certificate Revocation Lists (RFC 5280 section 5)
// ---------------------------------------------------------------------------

pub const RevokedCertificate = struct {
    /// DER INTEGER value (no tag or length).
    serial: []const u8,
    revocation_time: i64,
    /// Full DER issuer Name from the CertificateIssuer entry extension.
    certificate_issuer: ?[]const u8 = null,
    /// CRLReason enumerated value; 8 means removeFromCRL.
    reason: ?u8 = null,
};

pub const Crl = struct {
    tbs: []const u8,
    signature: []const u8,
    issuer_common_name: []const u8,
    issuer_name: []const u8,
    this_update: i64,
    next_update: ?i64,
    /// CRLNumber extension value (DER INTEGER content).
    crl_number: ?[]const u8 = null,
    /// DeltaCRLIndicator BaseCRLNumber (DER INTEGER content).
    base_crl_number: ?[]const u8 = null,
    /// Full DER IssuingDistributionPoint SEQUENCE, when present.
    issuing_distribution_point: ?[]const u8 = null,
    indirect_crl: bool = false,
    /// Allocated by `parseCrl`; call `deinit` on the value.
    revoked: []const RevokedCertificate,

    pub fn deinit(self: *Crl, gpa: std.mem.Allocator) void {
        if (self.revoked.len > 0) gpa.free(self.revoked);
        self.* = undefined;
    }

    pub fn verifySignedBy(self: Crl, issuer: Certificate) bool {
        const signature = EcdsaSignature.fromDer(self.signature) catch return false;
        signature.verify(self.tbs, issuer.public_key) catch return false;
        return true;
    }

    pub fn findEntry(self: Crl, issuer_name: []const u8, serial: []const u8) ?RevokedCertificate {
        var effective_issuer = self.issuer_name;
        for (self.revoked) |entry| {
            if (entry.certificate_issuer) |explicit_issuer| effective_issuer = explicit_issuer;
            if (!std.mem.eql(u8, effective_issuer, issuer_name)) continue;
            if (std.mem.eql(u8, entry.serial, serial)) return entry;
        }
        return null;
    }

    pub fn isRevoked(self: Crl, serial: []const u8) ?RevokedCertificate {
        for (self.revoked) |entry| {
            if (std.mem.eql(u8, entry.serial, serial)) return entry;
        }
        return null;
    }

    pub fn covers(self: Crl, now: i64) bool {
        if (now < self.this_update) return false;
        if (self.next_update) |expiry| {
            if (now > expiry) return false;
        }
        return true;
    }
};

const ParsedCrlExtensions = struct {
    crl_number: ?[]const u8 = null,
    base_crl_number: ?[]const u8 = null,
    issuing_distribution_point: ?[]const u8 = null,
    indirect_crl: bool = false,
};

const ParsedCrlEntryExtensions = struct {
    certificate_issuer: ?[]const u8 = null,
    reason: ?u8 = null,
};

fn parseCrlExtensions(extensions: []const u8) Error!ParsedCrlExtensions {
    var parsed = ParsedCrlExtensions{};
    var index: usize = 0;
    while (index < extensions.len) {
        const extension = try next(extensions, &index);
        if (extension.tag != 0x30) return error.InvalidTag;

        var extension_index: usize = 0;
        const oid = try next(extension.value, &extension_index);
        if (oid.tag != 0x06) return error.InvalidTag;
        var value = try next(extension.value, &extension_index);
        var critical = false;
        if (value.tag == 0x01) {
            if (value.value.len != 1) return error.InvalidCertificate;
            critical = value.value[0] != 0;
            value = try next(extension.value, &extension_index);
        }
        if (value.tag != 0x04 or extension_index != extension.value.len) {
            return error.InvalidCertificate;
        }

        var recognized = true;
        if (std.mem.eql(u8, oid.value, &oid_crl_number)) {
            if (critical) return error.InvalidCertificate;
            if (parsed.crl_number != null) return error.InvalidCertificate;
            parsed.crl_number = try parseCrlInteger(value.value);
        } else if (std.mem.eql(u8, oid.value, &oid_delta_crl_indicator)) {
            if (!critical) return error.InvalidCertificate;
            if (parsed.base_crl_number != null) return error.InvalidCertificate;
            parsed.base_crl_number = try parseCrlInteger(value.value);
        } else if (std.mem.eql(u8, oid.value, &oid_issuing_distribution_point)) {
            if (!critical or parsed.issuing_distribution_point != null) {
                return error.InvalidCertificate;
            }
            const idp = try parseIssuingDistributionPoint(value.value);
            parsed.issuing_distribution_point = idp.raw;
            parsed.indirect_crl = idp.indirect_crl;
        } else {
            recognized = false;
        }
        if (critical and !recognized) return error.UnsupportedAlgorithm;
    }
    if (parsed.base_crl_number != null and parsed.crl_number == null) {
        return error.InvalidCertificate;
    }
    return parsed;
}

fn parseCrlInteger(value: []const u8) Error![]const u8 {
    var index: usize = 0;
    const integer = try next(value, &index);
    if (integer.tag != 0x02 or integer.value.len == 0 or integer.value.len > 20 or
        index != value.len)
    {
        return error.InvalidCertificate;
    }
    if ((integer.value[0] & 0x80) != 0) return error.InvalidCertificate;
    return integer.value;
}

const ParsedIssuingDistributionPoint = struct {
    raw: []const u8,
    indirect_crl: bool,
};

fn parseIssuingDistributionPoint(value: []const u8) Error!ParsedIssuingDistributionPoint {
    var value_index: usize = 0;
    const sequence = try next(value, &value_index);
    if (sequence.tag != 0x30 or value_index != value.len) return error.InvalidCertificate;

    var indirect = false;
    var cert_scope_flags: u8 = 0;
    var index: usize = 0;
    while (index < sequence.value.len) {
        const field = try next(sequence.value, &index);
        switch (field.tag) {
            0xA0, 0x83 => {},
            0x81, 0x82, 0x85 => {
                if (field.value.len != 1) return error.InvalidCertificate;
                if (field.value[0] != 0) cert_scope_flags += 1;
            },
            0x84 => {
                if (field.value.len != 1) return error.InvalidCertificate;
                indirect = field.value[0] != 0;
            },
            else => return error.InvalidCertificate,
        }
    }
    if (cert_scope_flags > 1) return error.InvalidCertificate;
    return .{ .raw = sequence.raw, .indirect_crl = indirect };
}

fn parseCrlEntryExtensions(extensions: []const u8) Error!ParsedCrlEntryExtensions {
    var parsed = ParsedCrlEntryExtensions{};
    var index: usize = 0;
    while (index < extensions.len) {
        const extension = try next(extensions, &index);
        if (extension.tag != 0x30) return error.InvalidTag;

        var extension_index: usize = 0;
        const oid = try next(extension.value, &extension_index);
        if (oid.tag != 0x06) return error.InvalidTag;
        var value = try next(extension.value, &extension_index);
        var critical = false;
        if (value.tag == 0x01) {
            if (value.value.len != 1) return error.InvalidCertificate;
            critical = value.value[0] != 0;
            value = try next(extension.value, &extension_index);
        }
        if (value.tag != 0x04 or extension_index != extension.value.len) {
            return error.InvalidCertificate;
        }

        var recognized = true;
        if (std.mem.eql(u8, oid.value, &oid_certificate_issuer)) {
            if (!critical or parsed.certificate_issuer != null) return error.InvalidCertificate;
            parsed.certificate_issuer = try parseCertificateIssuer(value.value);
        } else if (std.mem.eql(u8, oid.value, &oid_crl_reason)) {
            if (parsed.reason != null) return error.InvalidCertificate;
            var reason_index: usize = 0;
            const enumerated = try next(value.value, &reason_index);
            if (enumerated.tag != 0x0A or enumerated.value.len != 1 or
                enumerated.value[0] > 10 or reason_index != value.value.len)
            {
                return error.InvalidCertificate;
            }
            parsed.reason = enumerated.value[0];
        } else {
            recognized = false;
        }
        if (critical and !recognized) return error.UnsupportedAlgorithm;
    }
    return parsed;
}

fn parseCertificateIssuer(value: []const u8) Error![]const u8 {
    var value_index: usize = 0;
    const names = try next(value, &value_index);
    if (names.tag != 0x30 or names.value.len == 0 or value_index != value.len) {
        return error.InvalidCertificate;
    }

    var issuer_name: ?[]const u8 = null;
    var index: usize = 0;
    while (index < names.value.len) {
        const name = try next(names.value, &index);
        if (name.tag != 0xA4) continue; // directoryName [4] EXPLICIT Name
        if (issuer_name != null) return error.InvalidCertificate;
        var name_index: usize = 0;
        const directory_name = try next(name.value, &name_index);
        if (directory_name.tag != 0x30 or name_index != name.value.len) {
            return error.InvalidCertificate;
        }
        issuer_name = directory_name.raw;
    }
    return issuer_name orelse error.InvalidCertificate;
}

/// Parses a DER CertificateList. Only ECDSA-SHA256 signatures are accepted,
/// matching the certificate parser. Supports direct/indirect and delta CRLs.
pub fn parseCrl(gpa: std.mem.Allocator, der: []const u8) Error!Crl {
    var outer_index: usize = 0;
    const outer = try next(der, &outer_index);
    if (outer.tag != 0x30 or outer_index != der.len) return error.InvalidTag;

    var index: usize = 0;
    const tbs = try next(outer.value, &index);
    if (tbs.tag != 0x30) return error.InvalidTag;
    const signature_algorithm = try next(outer.value, &index);
    if (signature_algorithm.tag != 0x30) return error.InvalidTag;
    const signature_bits = try next(outer.value, &index);
    if (signature_bits.tag != 0x03) return error.InvalidTag;
    if (index != outer.value.len) return error.InvalidLength;
    if (!isSingleOid(signature_algorithm.value, &oid_ecdsa_sha256)) {
        return error.UnsupportedAlgorithm;
    }
    if (signature_bits.value.len < 2 or signature_bits.value[0] != 0) {
        return error.InvalidCertificate;
    }

    var tbs_index: usize = 0;
    // version INTEGER OPTIONAL (v2 is 1)
    if (tbs.value.len > 0 and tbs.value[0] == 0x02) _ = try next(tbs.value, &tbs_index);
    const inner_algorithm = try next(tbs.value, &tbs_index);
    if (inner_algorithm.tag != 0x30) return error.InvalidTag;
    const issuer = try next(tbs.value, &tbs_index);
    if (issuer.tag != 0x30) return error.InvalidTag;
    const this_update = try next(tbs.value, &tbs_index);
    const this_update_time = try parseTime(this_update.tag, this_update.value);

    var next_update: ?i64 = null;
    if (tbs_index < tbs.value.len and
        (tbs.value[tbs_index] == 0x17 or tbs.value[tbs_index] == 0x18))
    {
        const update = try next(tbs.value, &tbs_index);
        next_update = try parseTime(update.tag, update.value);
    }

    var revoked: []const RevokedCertificate = &.{};
    if (tbs_index < tbs.value.len and tbs.value[tbs_index] == 0x30) {
        const list = try next(tbs.value, &tbs_index);

        var count: usize = 0;
        var scan: usize = 0;
        while (scan < list.value.len) : (count += 1) {
            const entry = try next(list.value, &scan);
            if (entry.tag != 0x30) return error.InvalidTag;
        }

        const entries = try gpa.alloc(RevokedCertificate, count);
        errdefer gpa.free(entries);

        var entry_index: usize = 0;
        var position: usize = 0;
        while (entry_index < list.value.len) : (position += 1) {
            const entry = try next(list.value, &entry_index);
            var inner: usize = 0;
            const serial = try next(entry.value, &inner);
            if (serial.tag != 0x02) return error.InvalidTag;
            const date = try next(entry.value, &inner);
            var entry_extensions = ParsedCrlEntryExtensions{};
            if (inner < entry.value.len) {
                const extensions = try next(entry.value, &inner);
                if (extensions.tag != 0x30 or inner != entry.value.len) {
                    return error.InvalidCertificate;
                }
                entry_extensions = try parseCrlEntryExtensions(extensions.value);
            }
            entries[position] = .{
                .serial = serial.value,
                .revocation_time = try parseTime(date.tag, date.value),
                .certificate_issuer = entry_extensions.certificate_issuer,
                .reason = entry_extensions.reason,
            };
        }
        revoked = entries;
    }

    var parsed_extensions = ParsedCrlExtensions{};
    if (tbs_index < tbs.value.len) {
        const wrapper = try next(tbs.value, &tbs_index);
        if (wrapper.tag != 0xA0) return error.InvalidCertificate;
        var wrapper_index: usize = 0;
        const extensions = try next(wrapper.value, &wrapper_index);
        if (extensions.tag != 0x30 or wrapper_index != wrapper.value.len) {
            return error.InvalidCertificate;
        }
        parsed_extensions = try parseCrlExtensions(extensions.value);
    }
    if (tbs_index != tbs.value.len) return error.InvalidLength;
    if (!parsed_extensions.indirect_crl) {
        for (revoked) |entry| {
            if (entry.certificate_issuer != null) return error.InvalidCertificate;
        }
    }

    return .{
        .tbs = tbs.raw,
        .signature = signature_bits.value[1..],
        .issuer_common_name = try findCommonName(issuer.value),
        .issuer_name = issuer.raw,
        .this_update = this_update_time,
        .next_update = next_update,
        .crl_number = parsed_extensions.crl_number,
        .base_crl_number = parsed_extensions.base_crl_number,
        .issuing_distribution_point = parsed_extensions.issuing_distribution_point,
        .indirect_crl = parsed_extensions.indirect_crl,
        .revoked = revoked,
    };
}

/// Runs `validateChain` and then checks every chain element against `crl`.
/// Direct and indirect CRLs are supported. A delta CRL must be combined with
/// its base via `validateChainWithCrlAndDelta`.
pub fn validateChainWithCrl(
    chain: []const Certificate,
    roots: []const Certificate,
    now: i64,
    crl: Crl,
) ChainError!void {
    try validateChain(chain, roots, now);
    if (crl.base_crl_number != null) return error.DeltaCrlRequiresBase;
    _ = try validateCrlSignature(chain, roots, now, crl);

    for (chain) |certificate| {
        if (crl.findEntry(certificate.issuer_name, certificate.serial)) |entry| {
            if (entry.reason == 8) continue;
            return error.Revoked;
        }
    }
}

/// Validates a chain using a complete base CRL plus a delta CRL. The issuer and
/// scope must match, and CRL numbers must satisfy RFC 5280 section 5.2.4.
pub fn validateChainWithCrlAndDelta(
    chain: []const Certificate,
    roots: []const Certificate,
    now: i64,
    base: Crl,
    delta: Crl,
) ChainError!void {
    try validateChain(chain, roots, now);
    if (base.base_crl_number != null) return error.DeltaCrlRequiresBase;
    const base_signer = try validateCrlSignature(chain, roots, now, base);
    const delta_signer = try validateCrlSignature(chain, roots, now, delta);

    if (!std.mem.eql(u8, base.issuer_name, delta.issuer_name) or
        !std.mem.eql(u8, base_signer.public_key_bits, delta_signer.public_key_bits))
    {
        return error.CrlScopeMismatch;
    }
    if (base.issuing_distribution_point == null) {
        if (delta.issuing_distribution_point != null) return error.CrlScopeMismatch;
    } else {
        const base_idp = base.issuing_distribution_point.?;
        const delta_idp = delta.issuing_distribution_point orelse return error.CrlScopeMismatch;
        if (!std.mem.eql(u8, base_idp, delta_idp)) return error.CrlScopeMismatch;
    }

    const base_number = base.crl_number orelse return error.CrlNumberMismatch;
    const delta_number = delta.crl_number orelse return error.CrlNumberMismatch;
    const base_reference = delta.base_crl_number orelse return error.CrlNumberMismatch;
    if (compareDerInteger(base_number, base_reference) == .lt or
        compareDerInteger(base_number, delta_number) != .lt)
    {
        return error.CrlNumberMismatch;
    }

    for (chain) |certificate| {
        var revoked = false;
        if (base.findEntry(certificate.issuer_name, certificate.serial)) |entry| {
            revoked = entry.reason != 8;
        }
        if (delta.findEntry(certificate.issuer_name, certificate.serial)) |entry| {
            revoked = entry.reason != 8;
        }
        if (revoked) return error.Revoked;
    }
}

fn validateCrlSignature(
    chain: []const Certificate,
    roots: []const Certificate,
    now: i64,
    crl: Crl,
) ChainError!Certificate {
    const issuer = findByName(chain, crl.issuer_name) orelse
        findByName(roots, crl.issuer_name) orelse
        return error.CrlNameMismatch;
    if (!crl.verifySignedBy(issuer)) return error.BadSignature;
    if (!crl.covers(now)) return error.CrlExpired;
    return issuer;
}

fn compareDerInteger(a: []const u8, b: []const u8) std.math.Order {
    var a_index: usize = 0;
    while (a_index + 1 < a.len and a[a_index] == 0) a_index += 1;
    var b_index: usize = 0;
    while (b_index + 1 < b.len and b[b_index] == 0) b_index += 1;
    const a_trimmed = a[a_index..];
    const b_trimmed = b[b_index..];
    if (a_trimmed.len < b_trimmed.len) return .lt;
    if (a_trimmed.len > b_trimmed.len) return .gt;
    return std.mem.order(u8, a_trimmed, b_trimmed);
}

fn findByName(chain: []const Certificate, name: []const u8) ?Certificate {
    for (chain) |certificate| {
        if (std.mem.eql(u8, certificate.subject_name, name)) return certificate;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Online Certificate Status Protocol (RFC 6960 basic responses)
// ---------------------------------------------------------------------------

pub const OcspResponseStatus = enum(u8) {
    successful = 0,
    malformed_request = 1,
    internal_error = 2,
    try_later = 3,
    sig_required = 5,
    unauthorized = 6,
};

pub const OcspCertStatus = enum {
    good,
    revoked,
    unknown,
};

pub const OcspHashAlgorithm = enum {
    sha1,
    sha256,
};

pub const OcspError = Error || error{
    UnsuccessfulOcspResponse,
    UnsupportedOcspResponseType,
    OcspMalformed,
    OcspSignatureInvalid,
    OcspCertIdMismatch,
    OcspNotYetValid,
    OcspExpired,
};

pub const OcspCertId = struct {
    hash_algorithm: OcspHashAlgorithm,
    issuer_name_hash: []const u8,
    issuer_key_hash: []const u8,
    serial: []const u8,

    pub fn matches(self: OcspCertId, issuer: Certificate, serial: []const u8) bool {
        if (!std.mem.eql(u8, self.serial, serial)) return false;
        return digestMatches(self.hash_algorithm, issuer.subject_name, self.issuer_name_hash) and
            digestMatches(self.hash_algorithm, issuer.public_key_bits, self.issuer_key_hash);
    }
};

pub const OcspSingleResponse = struct {
    cert_id: OcspCertId,
    status: OcspCertStatus,
    revocation_time: ?i64 = null,
    this_update: i64,
    next_update: ?i64 = null,
};

pub const BasicOcspResponse = struct {
    /// Exact DER ResponseData; this is what the responder signs.
    tbs: []const u8,
    /// DER-encoded ECDSA signature.
    signature: []const u8,
    produced_at: i64,
    responses: []const OcspSingleResponse,

    pub fn deinit(self: *BasicOcspResponse, gpa: std.mem.Allocator) void {
        if (self.responses.len > 0) gpa.free(self.responses);
        self.* = undefined;
    }

    pub fn verifySignedBy(self: BasicOcspResponse, issuer: Certificate) bool {
        const signature = EcdsaSignature.fromDer(self.signature) catch return false;
        signature.verify(self.tbs, issuer.public_key) catch return false;
        return true;
    }
};

pub const OcspResponse = struct {
    status: OcspResponseStatus,
    basic: ?BasicOcspResponse = null,

    pub fn deinit(self: *OcspResponse, gpa: std.mem.Allocator) void {
        if (self.basic) |*basic| basic.deinit(gpa);
        self.* = undefined;
    }

    /// Verifies the issuer signature, locates the matching CertID, and checks
    /// the recommended freshness interval. Nonce processing and delegated
    /// responder authorization are outside this teaching subset.
    pub fn verifyForCertificate(
        self: OcspResponse,
        certificate: Certificate,
        issuer: Certificate,
        now: i64,
    ) OcspError!OcspSingleResponse {
        if (self.status != .successful) return error.UnsuccessfulOcspResponse;
        const basic = self.basic orelse return error.OcspMalformed;
        if (!basic.verifySignedBy(issuer)) return error.OcspSignatureInvalid;

        for (basic.responses) |single| {
            if (!single.cert_id.matches(issuer, certificate.serial)) continue;
            if (now < single.this_update) return error.OcspNotYetValid;
            if (single.next_update) |next_update| {
                if (now > next_update) return error.OcspExpired;
            }
            return single;
        }
        return error.OcspCertIdMismatch;
    }
};

pub fn parseOcspResponse(gpa: std.mem.Allocator, der: []const u8) OcspError!OcspResponse {
    var outer_index: usize = 0;
    const outer = try next(der, &outer_index);
    if (outer.tag != 0x30 or outer_index != der.len) return error.OcspMalformed;

    var index: usize = 0;
    const status_tlv = try next(outer.value, &index);
    const status = try parseOcspStatus(status_tlv);
    if (status != .successful) {
        if (index != outer.value.len) return error.OcspMalformed;
        return .{ .status = status };
    }

    const wrapper = try next(outer.value, &index);
    if (wrapper.tag != 0xA0 or index != outer.value.len) return error.OcspMalformed;
    var wrapper_index: usize = 0;
    const response_bytes = try next(wrapper.value, &wrapper_index);
    if (response_bytes.tag != 0x30 or wrapper_index != wrapper.value.len) {
        return error.OcspMalformed;
    }

    var response_index: usize = 0;
    const response_type = try next(response_bytes.value, &response_index);
    if (response_type.tag != 0x06) return error.OcspMalformed;
    const response_octets = try next(response_bytes.value, &response_index);
    if (response_octets.tag != 0x04 or response_index != response_bytes.value.len) {
        return error.OcspMalformed;
    }
    if (!std.mem.eql(u8, response_type.value, &oid_ocsp_basic)) {
        return error.UnsupportedOcspResponseType;
    }

    const basic = parseBasicOcspResponse(gpa, response_octets.value) catch |err| return err;
    return .{ .status = status, .basic = basic };
}

fn parseOcspStatus(tlv: Tlv) OcspError!OcspResponseStatus {
    if (tlv.tag != 0x0A or tlv.value.len != 1) return error.OcspMalformed;
    return switch (tlv.value[0]) {
        0 => .successful,
        1 => .malformed_request,
        2 => .internal_error,
        3 => .try_later,
        5 => .sig_required,
        6 => .unauthorized,
        else => error.OcspMalformed,
    };
}

pub fn parseBasicOcspResponse(gpa: std.mem.Allocator, der: []const u8) OcspError!BasicOcspResponse {
    var outer_index: usize = 0;
    const outer = try next(der, &outer_index);
    if (outer.tag != 0x30 or outer_index != der.len) return error.OcspMalformed;

    var index: usize = 0;
    const tbs = try next(outer.value, &index);
    if (tbs.tag != 0x30) return error.OcspMalformed;
    const signature_algorithm = try next(outer.value, &index);
    if (signature_algorithm.tag != 0x30 or
        !isEcdsaSha256Algorithm(signature_algorithm.value))
    {
        return error.UnsupportedAlgorithm;
    }
    const signature_bits = try next(outer.value, &index);
    if (signature_bits.tag != 0x03 or signature_bits.value.len < 2 or
        signature_bits.value[0] != 0)
    {
        return error.OcspMalformed;
    }

    if (index < outer.value.len) {
        const certs = try next(outer.value, &index);
        if (certs.tag != 0xA0) return error.OcspMalformed;
        var certs_index: usize = 0;
        const certificate_list = try next(certs.value, &certs_index);
        if (certificate_list.tag != 0x30 or certs_index != certs.value.len) {
            return error.OcspMalformed;
        }
        var list_index: usize = 0;
        while (list_index < certificate_list.value.len) {
            const certificate = try next(certificate_list.value, &list_index);
            if (certificate.tag != 0x30) return error.OcspMalformed;
        }
    }
    if (index != outer.value.len) return error.OcspMalformed;

    const response_data = try parseOcspResponseData(gpa, tbs.value);
    return .{
        .tbs = tbs.raw,
        .signature = signature_bits.value[1..],
        .produced_at = response_data.produced_at,
        .responses = response_data.responses,
    };
}

fn isEcdsaSha256Algorithm(sequence: []const u8) bool {
    var index: usize = 0;
    const oid = next(sequence, &index) catch return false;
    if (oid.tag != 0x06 or !std.mem.eql(u8, oid.value, &oid_ecdsa_sha256)) return false;
    if (index == sequence.len) return true;
    const params = next(sequence, &index) catch return false;
    return params.tag == 0x05 and params.value.len == 0 and index == sequence.len;
}

const ParsedOcspResponseData = struct {
    produced_at: i64,
    responses: []OcspSingleResponse,
};

fn parseOcspResponseData(gpa: std.mem.Allocator, data: []const u8) OcspError!ParsedOcspResponseData {
    var index: usize = 0;
    if (index >= data.len) return error.OcspMalformed;

    if (data[index] == 0xA0) {
        const version_wrapper = try next(data, &index);
        var version_index: usize = 0;
        const version = try next(version_wrapper.value, &version_index);
        if (version.tag != 0x02 or version.value.len != 1 or version.value[0] != 0 or
            version_index != version_wrapper.value.len)
        {
            return error.UnsupportedAlgorithm;
        }
    }

    const responder_id = try next(data, &index);
    if (responder_id.tag != 0xA1 and responder_id.tag != 0xA2) return error.OcspMalformed;
    var responder_index: usize = 0;
    const responder_value = try next(responder_id.value, &responder_index);
    if (responder_index != responder_id.value.len) return error.OcspMalformed;
    if (responder_id.tag == 0xA1) {
        if (responder_value.tag != 0x30) return error.OcspMalformed;
    } else {
        if (responder_value.tag != 0x04 or responder_value.value.len != 20) {
            return error.OcspMalformed;
        }
    }

    const produced_at_tlv = try next(data, &index);
    const produced_at = try parseOcspGeneralizedTime(produced_at_tlv);

    const responses_sequence = try next(data, &index);
    if (responses_sequence.tag != 0x30 or responses_sequence.value.len == 0) {
        return error.OcspMalformed;
    }

    var count: usize = 0;
    var scan: usize = 0;
    while (scan < responses_sequence.value.len) : (count += 1) {
        const single = try next(responses_sequence.value, &scan);
        if (single.tag != 0x30) return error.OcspMalformed;
    }
    const responses = try gpa.alloc(OcspSingleResponse, count);
    errdefer gpa.free(responses);
    var parsed_count: usize = 0;
    var response_index: usize = 0;
    while (response_index < responses_sequence.value.len) : (parsed_count += 1) {
        const single = try next(responses_sequence.value, &response_index);
        responses[parsed_count] = try parseOcspSingleResponse(single.value);
    }

    if (index < data.len) {
        const extensions = try next(data, &index);
        if (extensions.tag != 0xA1 or index != data.len) return error.OcspMalformed;
    }

    return .{ .produced_at = produced_at, .responses = responses };
}

fn parseOcspSingleResponse(sequence: []const u8) OcspError!OcspSingleResponse {
    var index: usize = 0;
    const cert_id_tlv = try next(sequence, &index);
    if (cert_id_tlv.tag != 0x30) return error.OcspMalformed;
    const cert_id = try parseOcspCertId(cert_id_tlv.value);

    const status_tlv = try next(sequence, &index);
    var status: OcspCertStatus = undefined;
    var revocation_time: ?i64 = null;
    switch (status_tlv.tag) {
        0x80 => {
            if (status_tlv.value.len != 0) return error.OcspMalformed;
            status = .good;
        },
        0x82 => {
            if (status_tlv.value.len != 0) return error.OcspMalformed;
            status = .unknown;
        },
        0xA1 => {
            status = .revoked;
            var revoked_index: usize = 0;
            const time = try next(status_tlv.value, &revoked_index);
            revocation_time = try parseOcspGeneralizedTime(time);
            if (revoked_index < status_tlv.value.len) {
                const reason = try next(status_tlv.value, &revoked_index);
                if (reason.tag != 0xA0 or revoked_index != status_tlv.value.len) {
                    return error.OcspMalformed;
                }
                var reason_index: usize = 0;
                const enumerated = try next(reason.value, &reason_index);
                if (enumerated.tag != 0x0A or enumerated.value.len != 1 or
                    reason_index != reason.value.len)
                {
                    return error.OcspMalformed;
                }
            }
        },
        else => return error.OcspMalformed,
    }

    const this_update_tlv = try next(sequence, &index);
    const this_update = try parseOcspGeneralizedTime(this_update_tlv);

    var next_update: ?i64 = null;
    if (index < sequence.len and sequence[index] == 0xA0) {
        const wrapper = try next(sequence, &index);
        var wrapper_index: usize = 0;
        const time = try next(wrapper.value, &wrapper_index);
        if (wrapper_index != wrapper.value.len) return error.OcspMalformed;
        next_update = try parseOcspGeneralizedTime(time);
    }
    if (index < sequence.len and sequence[index] == 0xA1) {
        _ = try next(sequence, &index);
    }
    if (index != sequence.len) return error.OcspMalformed;

    return .{
        .cert_id = cert_id,
        .status = status,
        .revocation_time = revocation_time,
        .this_update = this_update,
        .next_update = next_update,
    };
}

fn parseOcspCertId(sequence: []const u8) OcspError!OcspCertId {
    var index: usize = 0;
    const hash_algorithm_tlv = try next(sequence, &index);
    if (hash_algorithm_tlv.tag != 0x30) return error.OcspMalformed;
    const hash_algorithm = try parseOcspHashAlgorithm(hash_algorithm_tlv.value);

    const issuer_name_hash = try next(sequence, &index);
    if (issuer_name_hash.tag != 0x04 or issuer_name_hash.value.len == 0) {
        return error.OcspMalformed;
    }
    const issuer_key_hash = try next(sequence, &index);
    if (issuer_key_hash.tag != 0x04 or issuer_key_hash.value.len == 0) {
        return error.OcspMalformed;
    }
    const serial = try next(sequence, &index);
    if (serial.tag != 0x02 or serial.value.len == 0 or index != sequence.len) {
        return error.OcspMalformed;
    }

    return .{
        .hash_algorithm = hash_algorithm,
        .issuer_name_hash = issuer_name_hash.value,
        .issuer_key_hash = issuer_key_hash.value,
        .serial = serial.value,
    };
}

fn parseOcspHashAlgorithm(sequence: []const u8) OcspError!OcspHashAlgorithm {
    var index: usize = 0;
    const oid = try next(sequence, &index);
    if (oid.tag != 0x06) return error.OcspMalformed;
    const algorithm: OcspHashAlgorithm = if (std.mem.eql(u8, oid.value, &oid_sha1))
        .sha1
    else if (std.mem.eql(u8, oid.value, &oid_sha256))
        .sha256
    else
        return error.UnsupportedAlgorithm;

    if (index < sequence.len) {
        const params = try next(sequence, &index);
        if (params.tag != 0x05 or params.value.len != 0) return error.OcspMalformed;
    }
    if (index != sequence.len) return error.OcspMalformed;
    return algorithm;
}

fn parseOcspGeneralizedTime(tlv: Tlv) OcspError!i64 {
    if (tlv.tag != 0x18) return error.OcspMalformed;
    return parseTime(0x18, tlv.value);
}

fn digestMatches(
    algorithm: OcspHashAlgorithm,
    data: []const u8,
    expected: []const u8,
) bool {
    switch (algorithm) {
        .sha1 => {
            var digest: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(data, &digest, .{});
            return expected.len == digest.len and std.mem.eql(u8, expected, &digest);
        },
        .sha256 => {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            return expected.len == digest.len and std.mem.eql(u8, expected, &digest);
        },
    }
}

// ---------------------------------------------------------------------------
// Builder
// ---------------------------------------------------------------------------

fn encodeLength(length: usize, buffer: *[4]u8) usize {
    if (length < 0x80) {
        buffer[0] = @intCast(length);
        return 1;
    }

    var bytes: usize = 0;
    var value = length;
    while (value != 0) : (value >>= 8) bytes += 1;

    buffer[0] = 0x80 | @as(u8, @intCast(bytes));
    var index: usize = 0;
    while (index < bytes) : (index += 1) {
        buffer[1 + index] = @truncate(length >> @intCast(8 * (bytes - 1 - index)));
    }
    return 1 + bytes;
}

fn appendTlv(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    tag: u8,
    value: []const u8,
) std.mem.Allocator.Error!void {
    try list.append(gpa, tag);
    var length_buffer: [4]u8 = undefined;
    const length_bytes = encodeLength(value.len, &length_buffer);
    try list.appendSlice(gpa, length_buffer[0..length_bytes]);
    try list.appendSlice(gpa, value);
}

fn encodeTlv(
    gpa: std.mem.Allocator,
    tag: u8,
    value: []const u8,
) std.mem.Allocator.Error![]u8 {
    var length_buffer: [4]u8 = undefined;
    const length_bytes = encodeLength(value.len, &length_buffer);

    const out = try gpa.alloc(u8, 1 + length_bytes + value.len);
    out[0] = tag;
    @memcpy(out[1..][0..length_bytes], length_buffer[0..length_bytes]);
    @memcpy(out[1 + length_bytes ..], value);
    return out;
}

fn appendName(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    common_name: []const u8,
) std.mem.Allocator.Error!void {
    var atv: std.ArrayList(u8) = .empty;
    defer atv.deinit(gpa);
    try appendTlv(gpa, &atv, 0x06, &oid_common_name);
    try appendTlv(gpa, &atv, 0x0C, common_name); // UTF8String

    // AttributeTypeAndValue is a SEQUENCE, and the RDN is a SET of those.
    var atv_sequence: std.ArrayList(u8) = .empty;
    defer atv_sequence.deinit(gpa);
    try appendTlv(gpa, &atv_sequence, 0x30, atv.items);

    var rdn: std.ArrayList(u8) = .empty;
    defer rdn.deinit(gpa);
    try appendTlv(gpa, &rdn, 0x31, atv_sequence.items);

    try appendTlv(gpa, list, 0x30, rdn.items); // RDNSequence
}

pub const SubjectAltName = union(enum) {
    dns: []const u8,
    uri: []const u8,
    ipv4: [4]u8,
    ipv6: [16]u8,
};

pub const Ipv4Constraint = struct {
    network: [4]u8,
    mask: [4]u8,
};

pub const Ipv6Constraint = struct {
    network: [16]u8,
    mask: [16]u8,
};

pub const GeneralSubtree = union(enum) {
    dns: []const u8,
    uri: []const u8,
    ipv4: Ipv4Constraint,
    ipv6: Ipv6Constraint,
};

pub const NameConstraintsInput = struct {
    permitted: []const GeneralSubtree = &.{},
    excluded: []const GeneralSubtree = &.{},
};

pub const SignedOptions = struct {
    issuer_common_name: []const u8,
    subject_common_name: []const u8,
    /// DER INTEGER value without tag/length.
    serial: []const u8,
    /// UTCTime strings such as `"250101000000Z"`.
    not_before: []const u8,
    not_after: []const u8,
    /// Adds `basicConstraints` with `cA` TRUE and marks it critical.
    is_ca: bool = false,
    /// Adds `basicConstraints.pathLenConstraint`. Requires `is_ca`.
    path_len: ?u8 = null,
    /// Adds a critical `keyUsage` extension (see `KeyUsage`).
    key_usage: ?u16 = null,
    /// Adds `subjectAltName` dNSName entries (non-critical).
    dns_names: []const []const u8 = &.{},
    /// Adds typed subjectAltName entries (non-critical).
    subject_alt_names: []const SubjectAltName = &.{},
    /// Adds a critical nameConstraints extension. Requires `is_ca`.
    name_constraints: ?NameConstraintsInput = null,
};

/// Builds a minimal self-signed v3 certificate for a P-256 key.
pub fn buildSelfSignedP256(
    gpa: std.mem.Allocator,
    key_pair: EcdsaKeyPair,
    common_name: []const u8,
    serial: []const u8,
    not_before: []const u8,
    not_after: []const u8,
) Error![]u8 {
    return buildSignedP256(gpa, key_pair, key_pair, .{
        .issuer_common_name = common_name,
        .subject_common_name = common_name,
        .serial = serial,
        .not_before = not_before,
        .not_after = not_after,
    });
}

/// Builds a v3 certificate for `subject_key`, signed by `issuer_key`.
/// `is_ca` adds the `basicConstraints` extension so the result can sign other
/// certificates.
pub fn buildSignedP256(
    gpa: std.mem.Allocator,
    subject_key: EcdsaKeyPair,
    issuer_key: EcdsaKeyPair,
    options: SignedOptions,
) Error![]u8 {
    const public_key = subject_key.public_key.toUncompressedSec1();

    var tbs: std.ArrayList(u8) = .empty;
    defer tbs.deinit(gpa);

    // version [0] EXPLICIT INTEGER 2 (v3)
    try appendTlv(gpa, &tbs, 0xA0, &[_]u8{ 0x02, 0x01, 0x02 });
    try appendTlv(gpa, &tbs, 0x02, options.serial);
    try tbs.appendSlice(gpa, &sig_alg_der);
    try appendName(gpa, &tbs, options.issuer_common_name);

    var validity: std.ArrayList(u8) = .empty;
    defer validity.deinit(gpa);
    try appendTlv(gpa, &validity, 0x17, options.not_before);
    try appendTlv(gpa, &validity, 0x17, options.not_after);
    try appendTlv(gpa, &tbs, 0x30, validity.items);

    try appendName(gpa, &tbs, options.subject_common_name);

    var algorithm: std.ArrayList(u8) = .empty;
    defer algorithm.deinit(gpa);
    try appendTlv(gpa, &algorithm, 0x06, &oid_ec_public_key);
    try appendTlv(gpa, &algorithm, 0x06, &oid_prime256v1);

    var key_bits: std.ArrayList(u8) = .empty;
    defer key_bits.deinit(gpa);
    try key_bits.append(gpa, 0);
    try key_bits.appendSlice(gpa, &public_key);

    var spki: std.ArrayList(u8) = .empty;
    defer spki.deinit(gpa);
    try appendTlv(gpa, &spki, 0x30, algorithm.items);
    try appendTlv(gpa, &spki, 0x03, key_bits.items);
    try appendTlv(gpa, &tbs, 0x30, spki.items);

    if (options.is_ca or
        options.key_usage != null or
        options.dns_names.len > 0 or
        options.subject_alt_names.len > 0 or
        options.name_constraints != null)
    {
        try appendExtensions(gpa, &tbs, options);
    }

    const tbs_der = try encodeTlv(gpa, 0x30, tbs.items);
    defer gpa.free(tbs_der);

    const signature = issuer_key.sign(tbs_der, null) catch return error.InvalidCertificate;
    var signature_buffer: [EcdsaSignature.der_encoded_length_max]u8 = undefined;
    const signature_der = signature.toDer(&signature_buffer);

    var signature_bits: std.ArrayList(u8) = .empty;
    defer signature_bits.deinit(gpa);
    try signature_bits.append(gpa, 0);
    try signature_bits.appendSlice(gpa, signature_der);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, tbs_der);
    try body.appendSlice(gpa, &sig_alg_der);
    try appendTlv(gpa, &body, 0x03, signature_bits.items);

    return encodeTlv(gpa, 0x30, body.items);
}

fn appendExtensions(
    gpa: std.mem.Allocator,
    tbs: *std.ArrayList(u8),
    options: SignedOptions,
) Error!void {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);

    if (options.is_ca) {
        var constraints: std.ArrayList(u8) = .empty;
        defer constraints.deinit(gpa);
        try appendTlv(gpa, &constraints, 0x01, &[_]u8{0xFF}); // cA TRUE
        if (options.path_len) |limit| {
            var encoded: [2]u8 = undefined;
            const integer = if (limit < 0x80) blk: {
                encoded[0] = limit;
                break :blk encoded[0..1];
            } else blk: {
                encoded[0] = 0;
                encoded[1] = limit;
                break :blk encoded[0..2];
            };
            try appendTlv(gpa, &constraints, 0x02, integer);
        }
        const constraints_der = try encodeTlv(gpa, 0x30, constraints.items);
        defer gpa.free(constraints_der);
        try appendExtension(gpa, &list, &oid_basic_constraints, true, constraints_der);
    } else if (options.path_len != null) {
        // Refuse to emit a pathLenConstraint without cA.
        return error.InvalidCertificate;
    }

    if (options.key_usage) |usage| {
        if (usage == 0) return error.InvalidCertificate;
        const usage_der = try encodeKeyUsage(gpa, usage);
        defer gpa.free(usage_der);
        try appendExtension(gpa, &list, &oid_key_usage, true, usage_der);
    }

    if (options.dns_names.len > 0 or options.subject_alt_names.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(gpa);
        for (options.dns_names) |name| {
            try appendTlv(gpa, &names, 0x82, name); // dNSName [2] IA5String
        }
        for (options.subject_alt_names) |name| {
            switch (name) {
                .dns => |dns| {
                    if (dns.len == 0) return error.InvalidCertificate;
                    try appendTlv(gpa, &names, 0x82, dns);
                },
                .uri => |uri| {
                    if (uri.len == 0) return error.InvalidCertificate;
                    try appendTlv(gpa, &names, 0x86, uri);
                },
                .ipv4 => |address| try appendTlv(gpa, &names, 0x87, &address),
                .ipv6 => |address| try appendTlv(gpa, &names, 0x87, &address),
            }
        }
        const names_der = try encodeTlv(gpa, 0x30, names.items);
        defer gpa.free(names_der);
        try appendExtension(gpa, &list, &oid_subject_alt_name, false, names_der);
    }

    if (options.name_constraints) |constraints| {
        if (!options.is_ca) return error.InvalidCertificate;
        if (constraints.permitted.len == 0 and constraints.excluded.len == 0) {
            return error.InvalidCertificate;
        }

        var sequence: std.ArrayList(u8) = .empty;
        defer sequence.deinit(gpa);
        if (constraints.permitted.len > 0) {
            var subtrees: std.ArrayList(u8) = .empty;
            defer subtrees.deinit(gpa);
            try appendGeneralSubtrees(gpa, &subtrees, constraints.permitted);
            try appendTlv(gpa, &sequence, 0xA0, subtrees.items);
        }
        if (constraints.excluded.len > 0) {
            var subtrees: std.ArrayList(u8) = .empty;
            defer subtrees.deinit(gpa);
            try appendGeneralSubtrees(gpa, &subtrees, constraints.excluded);
            try appendTlv(gpa, &sequence, 0xA1, subtrees.items);
        }

        const constraints_der = try encodeTlv(gpa, 0x30, sequence.items);
        defer gpa.free(constraints_der);
        try appendExtension(gpa, &list, &oid_name_constraints, true, constraints_der);
    }

    if (list.items.len == 0) return;

    const sequence_der = try encodeTlv(gpa, 0x30, list.items);
    defer gpa.free(sequence_der);
    try appendTlv(gpa, tbs, 0xA3, sequence_der);
}

fn appendGeneralSubtrees(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    subtrees: []const GeneralSubtree,
) Error!void {
    for (subtrees) |subtree| {
        var base: std.ArrayList(u8) = .empty;
        defer base.deinit(gpa);
        switch (subtree) {
            .dns => |name| {
                if (name.len == 0) return error.InvalidCertificate;
                try appendTlv(gpa, &base, 0x82, name);
            },
            .uri => |name| {
                if (name.len == 0) return error.InvalidCertificate;
                try appendTlv(gpa, &base, 0x86, name);
            },
            .ipv4 => |constraint| {
                var value: [8]u8 = undefined;
                @memcpy(value[0..4], &constraint.network);
                @memcpy(value[4..8], &constraint.mask);
                try appendTlv(gpa, &base, 0x87, &value);
            },
            .ipv6 => |constraint| {
                var value: [32]u8 = undefined;
                @memcpy(value[0..16], &constraint.network);
                @memcpy(value[16..32], &constraint.mask);
                try appendTlv(gpa, &base, 0x87, &value);
            },
        }
        const subtree_der = try encodeTlv(gpa, 0x30, base.items);
        defer gpa.free(subtree_der);
        try list.appendSlice(gpa, subtree_der);
    }
}

fn appendExtension(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    oid: []const u8,
    critical: bool,
    value_der: []const u8,
) std.mem.Allocator.Error!void {
    var extension: std.ArrayList(u8) = .empty;
    defer extension.deinit(gpa);
    try appendTlv(gpa, &extension, 0x06, oid);
    if (critical) try appendTlv(gpa, &extension, 0x01, &[_]u8{0xFF});
    try appendTlv(gpa, &extension, 0x04, value_der);

    const extension_der = try encodeTlv(gpa, 0x30, extension.items);
    defer gpa.free(extension_der);
    try list.appendSlice(gpa, extension_der);
}

fn encodeKeyUsage(gpa: std.mem.Allocator, usage: u16) std.mem.Allocator.Error![]u8 {
    var highest: usize = 0;
    var bit: usize = 0;
    while (bit < 9) : (bit += 1) {
        if ((usage & (@as(u16, 1) << @intCast(bit))) != 0) highest = bit;
    }
    const byte_count = highest / 8 + 1;

    var content: [3]u8 = undefined;
    content[0] = @intCast(byte_count * 8 - (highest + 1));
    var byte_index: usize = 0;
    while (byte_index < byte_count) : (byte_index += 1) {
        var value: u8 = 0;
        var offset: usize = 0;
        while (offset < 8) : (offset += 1) {
            const position = byte_index * 8 + offset;
            if (position < 9 and (usage & (@as(u16, 1) << @intCast(position))) != 0) {
                value |= @as(u8, 0x80) >> @intCast(offset);
            }
        }
        content[1 + byte_index] = value;
    }

    return encodeTlv(gpa, 0x03, content[0 .. 1 + byte_count]);
}

pub const CrlEntry = struct {
    /// DER INTEGER value (no tag or length).
    serial: []const u8,
    /// UTCTime string such as `"250501000000Z"`.
    revocation_time: []const u8,
    /// Adds a critical CertificateIssuer extension with this CN.
    certificate_issuer_common_name: ?[]const u8 = null,
    /// Adds a non-critical CRLReason extension; 8 means removeFromCRL.
    reason: ?u8 = null,
};

pub const CrlBuildOptions = struct {
    issuer_common_name: []const u8,
    this_update: []const u8,
    next_update: []const u8,
    entries: []const CrlEntry = &.{},
    /// DER INTEGER value without tag/length.
    crl_number: ?[]const u8 = null,
    /// DeltaCRLIndicator BaseCRLNumber; requires `crl_number`.
    base_crl_number: ?[]const u8 = null,
    /// Emits IssuingDistributionPoint with indirectCRL TRUE.
    indirect_crl: bool = false,
};

/// Builds a v2 CRL signed by `issuer_key`. `this_update` and `next_update`
/// are UTCTime strings. This compatibility wrapper emits no CRL extensions.
pub fn buildCrl(
    gpa: std.mem.Allocator,
    issuer_key: EcdsaKeyPair,
    issuer_common_name: []const u8,
    this_update: []const u8,
    next_update: []const u8,
    entries: []const CrlEntry,
) Error![]u8 {
    return buildCrlWithOptions(gpa, issuer_key, .{
        .issuer_common_name = issuer_common_name,
        .this_update = this_update,
        .next_update = next_update,
        .entries = entries,
    });
}

pub fn buildCrlWithOptions(
    gpa: std.mem.Allocator,
    issuer_key: EcdsaKeyPair,
    options: CrlBuildOptions,
) Error![]u8 {
    if (options.base_crl_number != null and options.crl_number == null) {
        return error.InvalidCertificate;
    }
    if (options.crl_number) |number| try validateCrlNumber(number);
    if (options.base_crl_number) |number| try validateCrlNumber(number);

    var tbs: std.ArrayList(u8) = .empty;
    defer tbs.deinit(gpa);

    try appendTlv(gpa, &tbs, 0x02, &[_]u8{0x01}); // v2
    try tbs.appendSlice(gpa, &sig_alg_der);
    try appendName(gpa, &tbs, options.issuer_common_name);
    try appendTlv(gpa, &tbs, 0x17, options.this_update);
    try appendTlv(gpa, &tbs, 0x17, options.next_update);

    if (options.entries.len > 0) {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(gpa);
        for (options.entries) |entry| {
            if (!options.indirect_crl and entry.certificate_issuer_common_name != null) {
                return error.InvalidCertificate;
            }
            if (entry.reason) |reason| {
                if (reason > 10) return error.InvalidCertificate;
            }
            var one: std.ArrayList(u8) = .empty;
            defer one.deinit(gpa);
            try appendTlv(gpa, &one, 0x02, entry.serial);
            try appendTlv(gpa, &one, 0x17, entry.revocation_time);

            var entry_extensions: std.ArrayList(u8) = .empty;
            defer entry_extensions.deinit(gpa);
            if (entry.certificate_issuer_common_name) |common_name| {
                var directory_name: std.ArrayList(u8) = .empty;
                defer directory_name.deinit(gpa);
                try appendName(gpa, &directory_name, common_name);
                var names_content: std.ArrayList(u8) = .empty;
                defer names_content.deinit(gpa);
                try appendTlv(gpa, &names_content, 0xA4, directory_name.items);
                const names_der = try encodeTlv(gpa, 0x30, names_content.items);
                defer gpa.free(names_der);
                try appendExtension(
                    gpa,
                    &entry_extensions,
                    &oid_certificate_issuer,
                    true,
                    names_der,
                );
            }
            if (entry.reason) |reason| {
                const reason_der = try encodeTlv(gpa, 0x0A, &[_]u8{reason});
                defer gpa.free(reason_der);
                try appendExtension(gpa, &entry_extensions, &oid_crl_reason, false, reason_der);
            }
            if (entry_extensions.items.len > 0) {
                try appendTlv(gpa, &one, 0x30, entry_extensions.items);
            }
            try appendTlv(gpa, &list, 0x30, one.items);
        }
        try appendTlv(gpa, &tbs, 0x30, list.items);
    }

    var crl_extensions: std.ArrayList(u8) = .empty;
    defer crl_extensions.deinit(gpa);
    if (options.crl_number) |number| {
        const number_der = try encodeTlv(gpa, 0x02, number);
        defer gpa.free(number_der);
        try appendExtension(gpa, &crl_extensions, &oid_crl_number, false, number_der);
    }
    if (options.base_crl_number) |number| {
        const number_der = try encodeTlv(gpa, 0x02, number);
        defer gpa.free(number_der);
        try appendExtension(
            gpa,
            &crl_extensions,
            &oid_delta_crl_indicator,
            true,
            number_der,
        );
    }
    if (options.indirect_crl) {
        var idp_content: std.ArrayList(u8) = .empty;
        defer idp_content.deinit(gpa);
        try appendTlv(gpa, &idp_content, 0x84, &[_]u8{0xFF});
        const idp_der = try encodeTlv(gpa, 0x30, idp_content.items);
        defer gpa.free(idp_der);
        try appendExtension(
            gpa,
            &crl_extensions,
            &oid_issuing_distribution_point,
            true,
            idp_der,
        );
    }
    if (crl_extensions.items.len > 0) {
        const extensions_der = try encodeTlv(gpa, 0x30, crl_extensions.items);
        defer gpa.free(extensions_der);
        try appendTlv(gpa, &tbs, 0xA0, extensions_der);
    }

    const tbs_der = try encodeTlv(gpa, 0x30, tbs.items);
    defer gpa.free(tbs_der);

    const signature = issuer_key.sign(tbs_der, null) catch return error.InvalidCertificate;
    var signature_buffer: [EcdsaSignature.der_encoded_length_max]u8 = undefined;
    const signature_der = signature.toDer(&signature_buffer);

    var signature_bits: std.ArrayList(u8) = .empty;
    defer signature_bits.deinit(gpa);
    try signature_bits.append(gpa, 0);
    try signature_bits.appendSlice(gpa, signature_der);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, tbs_der);
    try body.appendSlice(gpa, &sig_alg_der);
    try appendTlv(gpa, &body, 0x03, signature_bits.items);

    return encodeTlv(gpa, 0x30, body.items);
}

fn validateCrlNumber(number: []const u8) Error!void {
    if (number.len == 0 or number.len > 20 or (number[0] & 0x80) != 0) {
        return error.InvalidCertificate;
    }
    if (number.len > 1 and number[0] == 0 and (number[1] & 0x80) == 0) {
        return error.InvalidCertificate;
    }
}

pub const OcspSingleResponseInput = struct {
    /// DER INTEGER value without tag/length.
    serial: []const u8,
    status: OcspCertStatus,
    /// Required when `status == .revoked`; GeneralizedTime string.
    revocation_time: ?[]const u8 = null,
    /// GeneralizedTime string such as `"250601000000Z"`.
    this_update: []const u8,
    /// Optional GeneralizedTime string.
    next_update: ?[]const u8 = null,
};

pub const OcspBuildOptions = struct {
    hash_algorithm: OcspHashAlgorithm = .sha1,
    produced_at: []const u8,
    responses: []const OcspSingleResponseInput,
};

/// Builds a signed basic OCSP response. The responder ID is `byKey` and the
/// response is signed directly by the certificate issuer; delegated responder
/// certificates and nonce extensions are outside this teaching subset.
pub fn buildBasicOcspResponse(
    gpa: std.mem.Allocator,
    issuer_key: EcdsaKeyPair,
    issuer: Certificate,
    options: OcspBuildOptions,
) Error![]u8 {
    if (options.responses.len == 0) return error.InvalidCertificate;
    _ = try parseTime(0x18, options.produced_at);

    var response_data: std.ArrayList(u8) = .empty;
    defer response_data.deinit(gpa);

    var responder_id: std.ArrayList(u8) = .empty;
    defer responder_id.deinit(gpa);
    var key_hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(issuer.public_key_bits, &key_hash, .{});
    try appendTlv(gpa, &responder_id, 0x04, &key_hash);
    try appendTlv(gpa, &response_data, 0xA2, responder_id.items);
    try appendTlv(gpa, &response_data, 0x18, options.produced_at);

    var responses: std.ArrayList(u8) = .empty;
    defer responses.deinit(gpa);
    for (options.responses) |single| {
        try appendOcspSingleResponse(gpa, &responses, issuer, options.hash_algorithm, single);
    }
    try appendTlv(gpa, &response_data, 0x30, responses.items);

    const tbs_der = try encodeTlv(gpa, 0x30, response_data.items);
    defer gpa.free(tbs_der);
    const signature = issuer_key.sign(tbs_der, null) catch return error.InvalidCertificate;
    var signature_buffer: [EcdsaSignature.der_encoded_length_max]u8 = undefined;
    const signature_der = signature.toDer(&signature_buffer);

    var basic_body: std.ArrayList(u8) = .empty;
    defer basic_body.deinit(gpa);
    try basic_body.appendSlice(gpa, tbs_der);
    try basic_body.appendSlice(gpa, &sig_alg_der);
    var signature_bits: std.ArrayList(u8) = .empty;
    defer signature_bits.deinit(gpa);
    try signature_bits.append(gpa, 0);
    try signature_bits.appendSlice(gpa, signature_der);
    try appendTlv(gpa, &basic_body, 0x03, signature_bits.items);
    const basic_der = try encodeTlv(gpa, 0x30, basic_body.items);
    defer gpa.free(basic_der);

    var response_bytes: std.ArrayList(u8) = .empty;
    defer response_bytes.deinit(gpa);
    try appendTlv(gpa, &response_bytes, 0x06, &oid_ocsp_basic);
    try appendTlv(gpa, &response_bytes, 0x04, basic_der);
    const response_bytes_der = try encodeTlv(gpa, 0x30, response_bytes.items);
    defer gpa.free(response_bytes_der);

    var outer: std.ArrayList(u8) = .empty;
    defer outer.deinit(gpa);
    try appendTlv(gpa, &outer, 0x0A, &[_]u8{0}); // successful
    try appendTlv(gpa, &outer, 0xA0, response_bytes_der);
    return encodeTlv(gpa, 0x30, outer.items);
}

fn appendOcspSingleResponse(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    issuer: Certificate,
    hash_algorithm: OcspHashAlgorithm,
    input: OcspSingleResponseInput,
) Error!void {
    _ = try parseTime(0x18, input.this_update);

    var single: std.ArrayList(u8) = .empty;
    defer single.deinit(gpa);
    try appendOcspCertId(gpa, &single, issuer, hash_algorithm, input.serial);

    switch (input.status) {
        .good => try appendTlv(gpa, &single, 0x80, &.{}),
        .unknown => try appendTlv(gpa, &single, 0x82, &.{}),
        .revoked => {
            const revocation_time = input.revocation_time orelse return error.InvalidCertificate;
            _ = try parseTime(0x18, revocation_time);
            var revoked: std.ArrayList(u8) = .empty;
            defer revoked.deinit(gpa);
            try appendTlv(gpa, &revoked, 0x18, revocation_time);
            try appendTlv(gpa, &single, 0xA1, revoked.items);
        },
    }

    try appendTlv(gpa, &single, 0x18, input.this_update);
    if (input.next_update) |next_update| {
        _ = try parseTime(0x18, next_update);
        var wrapper: std.ArrayList(u8) = .empty;
        defer wrapper.deinit(gpa);
        try appendTlv(gpa, &wrapper, 0x18, next_update);
        try appendTlv(gpa, &single, 0xA0, wrapper.items);
    }

    try appendTlv(gpa, list, 0x30, single.items);
}

fn appendOcspCertId(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    issuer: Certificate,
    hash_algorithm: OcspHashAlgorithm,
    serial: []const u8,
) Error!void {
    if (serial.len == 0) return error.InvalidCertificate;
    var cert_id: std.ArrayList(u8) = .empty;
    defer cert_id.deinit(gpa);

    try cert_id.appendSlice(gpa, switch (hash_algorithm) {
        .sha1 => &sha1_alg_der,
        .sha256 => &sha256_alg_der,
    });
    try appendOcspDigest(gpa, &cert_id, hash_algorithm, issuer.subject_name);
    try appendOcspDigest(gpa, &cert_id, hash_algorithm, issuer.public_key_bits);
    try appendTlv(gpa, &cert_id, 0x02, serial);
    try appendTlv(gpa, list, 0x30, cert_id.items);
}

fn appendOcspDigest(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    hash_algorithm: OcspHashAlgorithm,
    data: []const u8,
) Error!void {
    switch (hash_algorithm) {
        .sha1 => {
            var digest: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(data, &digest, .{});
            try appendTlv(gpa, list, 0x04, &digest);
        },
        .sha256 => {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            try appendTlv(gpa, list, 0x04, &digest);
        },
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testKeyPair(io: std.Io) EcdsaKeyPair {
    return EcdsaKeyPair.generate(io);
}

test "self-signed certificate round trips and verifies" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const key_pair = testKeyPair(io);
    const der = try buildSelfSignedP256(
        gpa,
        key_pair,
        "rtc-zig",
        &[_]u8{0x01},
        "250101000000Z",
        "350101000000Z",
    );
    defer gpa.free(der);

    const certificate = try parse(der);
    try std.testing.expectEqualStrings("rtc-zig", certificate.common_name);
    const expected_sec1 = key_pair.public_key.toUncompressedSec1();
    const actual_sec1 = certificate.public_key.toUncompressedSec1();
    try std.testing.expectEqualSlices(u8, &expected_sec1, &actual_sec1);
    try std.testing.expect(certificate.verify());
}

test "certificate verification rejects tampering" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const key_pair = testKeyPair(io);
    const der = try buildSelfSignedP256(
        gpa,
        key_pair,
        "rtc-zig",
        &[_]u8{0x02},
        "250101000000Z",
        "350101000000Z",
    );
    defer gpa.free(der);

    // Flip a byte inside the subject CN: DER stays parseable, the signature
    // no longer matches the TBS.
    const tampered = try gpa.dupe(u8, der);
    defer gpa.free(tampered);
    const position = std.mem.indexOf(u8, tampered, "rtc-zig").?;
    tampered[position] ^= 0x01;
    const bad = try parse(tampered);
    try std.testing.expect(!bad.verify());

    // Corrupt only the signature: the public key still parses.
    const signature_tampered = try gpa.dupe(u8, der);
    defer gpa.free(signature_tampered);
    signature_tampered[der.len - 1] ^= 0x01;
    const bad_signature = try parse(signature_tampered);
    try std.testing.expect(!bad_signature.verify());
}

test "certificate parsing rejects bad DER" {
    try std.testing.expectError(error.Truncated, parse(&[_]u8{ 0x30, 0x05, 0x30 }));
    try std.testing.expectError(error.InvalidTag, parse(&[_]u8{ 0x31, 0x00 }));
    try std.testing.expectError(error.InvalidLength, parse(&[_]u8{ 0x30, 0x80 }));
}

test "certificate times parse to unix seconds" {
    try std.testing.expectEqual(@as(i64, 1735689600), try parseTime(0x17, "250101000000Z"));
    try std.testing.expectEqual(@as(i64, 1735689600), try parseTime(0x18, "20250101000000Z"));
    try std.testing.expectEqual(@as(i64, 946684800), try parseTime(0x17, "000101000000Z"));
    try std.testing.expectError(error.InvalidCertificate, parseTime(0x17, "250101000000"));
    try std.testing.expectError(error.InvalidCertificate, parseTime(0x17, "251301000000Z"));
}

test "chain validation links a leaf to a trusted root" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root_key = EcdsaKeyPair.generate(io);
    const leaf_key = EcdsaKeyPair.generate(io);

    const root_der = try buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "rtc-zig root",
        .serial = &[_]u8{0x10},
        .not_before = "200101000000Z",
        .not_after = "400101000000Z",
        .is_ca = true,
    });
    defer gpa.free(root_der);

    const leaf_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "rtc-zig leaf",
        .serial = &[_]u8{0x11},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
    });
    defer gpa.free(leaf_der);

    const root = try parse(root_der);
    const leaf = try parse(leaf_der);
    try std.testing.expect(root.is_ca);
    try std.testing.expect(!leaf.is_ca);
    try std.testing.expectEqualStrings("rtc-zig leaf", leaf.common_name);
    try std.testing.expectEqualStrings("rtc-zig root", leaf.issuer_common_name);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x11}, leaf.serial);
    try std.testing.expect(leaf.verifySignedBy(root));
    try std.testing.expect(root.verify());

    const now = try parseTime(0x17, "250601000000Z");
    try std.testing.expect(leaf.validAt(now));

    try validateChain(&[_]Certificate{leaf}, &[_]Certificate{root}, now);
    try validateChain(&[_]Certificate{ leaf, root }, &[_]Certificate{root}, now);

    // An empty chain and an unknown root are both rejected.
    try std.testing.expectError(error.EmptyChain, validateChain(&[_]Certificate{}, &[_]Certificate{root}, now));
    try std.testing.expectError(error.UntrustedRoot, validateChain(&[_]Certificate{leaf}, &[_]Certificate{}, now));
}

test "chain validation rejects expiry, mismatch, non-CA and tampering" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root_key = EcdsaKeyPair.generate(io);
    const leaf_key = EcdsaKeyPair.generate(io);
    const now = try parseTime(0x17, "250601000000Z");

    const root_der = try buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "root",
        .serial = &[_]u8{0x20},
        .not_before = "200101000000Z",
        .not_after = "400101000000Z",
        .is_ca = true,
    });
    defer gpa.free(root_der);
    const root = try parse(root_der);

    // Expired leaf.
    const expired_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "leaf",
        .serial = &[_]u8{0x21},
        .not_before = "230101000000Z",
        .not_after = "240101000000Z",
    });
    defer gpa.free(expired_der);
    try std.testing.expectError(
        error.Expired,
        validateChain(&[_]Certificate{try parse(expired_der)}, &[_]Certificate{root}, now),
    );

    // Issuer CN does not match the CA's subject CN.
    const misnamed_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "someone else",
        .subject_common_name = "leaf",
        .serial = &[_]u8{0x22},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
    });
    defer gpa.free(misnamed_der);
    const misnamed = try parse(misnamed_der);
    try std.testing.expectError(
        error.NameMismatch,
        validateChain(&[_]Certificate{ misnamed, root }, &[_]Certificate{root}, now),
    );

    // A certificate without basicConstraints cannot act as an issuer.
    const not_ca_der = try buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "impostor",
        .serial = &[_]u8{0x23},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
    });
    defer gpa.free(not_ca_der);
    const impostor_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "impostor",
        .subject_common_name = "leaf",
        .serial = &[_]u8{0x24},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
    });
    defer gpa.free(impostor_der);
    try std.testing.expectError(
        error.NotACertificateAuthority,
        validateChain(&[_]Certificate{ try parse(impostor_der), try parse(not_ca_der) }, &[_]Certificate{root}, now),
    );

    // Corrupt the leaf signature.
    const good_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "leaf",
        .serial = &[_]u8{0x25},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
    });
    defer gpa.free(good_der);
    const tampered = try gpa.dupe(u8, good_der);
    defer gpa.free(tampered);
    tampered[good_der.len - 1] ^= 0x01;
    try std.testing.expectError(
        error.BadSignature,
        validateChain(&[_]Certificate{ try parse(tampered), root }, &[_]Certificate{root}, now),
    );
}

test "keyUsage, pathLen and subjectAltName round trip" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const key_pair = EcdsaKeyPair.generate(io);
    const ca_usage = KeyUsage.key_cert_sign | KeyUsage.crl_sign;
    const root_der = try buildSignedP256(gpa, key_pair, key_pair, .{
        .issuer_common_name = "root",
        .subject_common_name = "root",
        .serial = &[_]u8{0x41},
        .not_before = "250101000000Z",
        .not_after = "350101000000Z",
        .is_ca = true,
        .path_len = 1,
        .key_usage = ca_usage,
    });
    defer gpa.free(root_der);

    const root = try parse(root_der);
    try std.testing.expect(root.is_ca);
    try std.testing.expectEqual(@as(?u8, 1), root.path_len);
    try std.testing.expectEqual(@as(?u16, ca_usage), root.key_usage);
    try std.testing.expect(root.allows(KeyUsage.key_cert_sign));
    try std.testing.expect(root.allows(KeyUsage.crl_sign));
    try std.testing.expect(!root.allows(KeyUsage.digital_signature));

    const names = [_][]const u8{ "rtc-zig.test", "*.example.com" };
    const alt_names = [_]SubjectAltName{
        .{ .ipv4 = .{ 192, 0, 2, 7 } },
        .{ .ipv6 = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } },
        .{ .uri = "https://service.example.com/path" },
    };
    const leaf_der = try buildSignedP256(gpa, EcdsaKeyPair.generate(io), key_pair, .{
        .issuer_common_name = "root",
        .subject_common_name = "leaf",
        .serial = &[_]u8{0x42},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .key_usage = KeyUsage.digital_signature,
        .dns_names = &names,
        .subject_alt_names = &alt_names,
    });
    defer gpa.free(leaf_der);

    const leaf = try parse(leaf_der);
    try std.testing.expectEqual(@as(?u16, KeyUsage.digital_signature), leaf.key_usage);
    try std.testing.expect(leaf.allows(KeyUsage.digital_signature));
    try std.testing.expect(!leaf.allows(KeyUsage.key_cert_sign));

    try std.testing.expect(leaf.matchesHost("rtc-zig.test"));
    try std.testing.expect(leaf.matchesHost("RTC-ZIG.TEST"));
    try std.testing.expect(leaf.matchesHost("a.example.com"));
    try std.testing.expect(leaf.matchesHost("A.EXAMPLE.COM"));
    try std.testing.expect(!leaf.matchesHost("a.b.example.com"));
    try std.testing.expect(!leaf.matchesHost("example.com"));
    try std.testing.expect(leaf.matchesHost("192.0.2.7"));
    try std.testing.expect(!leaf.matchesHost("192.0.2.8"));
    try std.testing.expect(leaf.matchesHost("2001:db8::1"));
    try std.testing.expect(leaf.matchesHost("[2001:db8::1]"));
    try std.testing.expect(!leaf.matchesHost("2001:db8::2"));
}

test "DNS and URI name constraint matching follows RFC 5280" {
    try std.testing.expect(hostConstraintMatches("example.com", "example.com", true));
    try std.testing.expect(hostConstraintMatches("example.com", "a.example.com", true));
    try std.testing.expect(!hostConstraintMatches("example.com", "badexample.com", true));
    try std.testing.expect(hostConstraintMatches(".example.com", "a.example.com", true));
    try std.testing.expect(!hostConstraintMatches(".example.com", "example.com", true));

    try std.testing.expect(hostConstraintMatches("api.example.com", "api.example.com", false));
    try std.testing.expect(!hostConstraintMatches("api.example.com", "x.api.example.com", false));
    try std.testing.expect(hostConstraintMatches(".example.com", "x.example.com", false));
    try std.testing.expect(!hostConstraintMatches(".example.com", "example.com", false));

    try std.testing.expectEqualStrings(
        "api.example.com",
        uriHost("https://user@api.example.com:8443/v1?q=1").?,
    );
    try std.testing.expect(uriHost("https://192.0.2.7/path") == null);
    try std.testing.expect(uriHost("relative/path") == null);
}

test "name constraints restrict DNS, URI and IP subject names" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const now = try parseTime(0x17, "250601000000Z");
    const root_key = EcdsaKeyPair.generate(io);
    const ca_key = EcdsaKeyPair.generate(io);
    const leaf_key = EcdsaKeyPair.generate(io);

    const root_der = try buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "root",
        .serial = &[_]u8{0x71},
        .not_before = "200101000000Z",
        .not_after = "400101000000Z",
        .is_ca = true,
        .path_len = 1,
        .key_usage = KeyUsage.key_cert_sign,
    });
    defer gpa.free(root_der);
    const root = try parse(root_der);

    const constraints = NameConstraintsInput{
        .permitted = &.{
            .{ .dns = "example.com" },
            .{ .uri = ".example.com" },
            .{ .ipv4 = .{
                .network = .{ 192, 0, 2, 0 },
                .mask = .{ 255, 255, 255, 0 },
            } },
            .{ .ipv6 = .{
                .network = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
                .mask = .{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 0, 0 },
            } },
        },
        .excluded = &.{
            .{ .dns = "bad.example.com" },
            .{ .ipv6 = .{
                .network = .{ 0x20, 0x01, 0x0d, 0xb8, 0xde, 0xad, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
                .mask = .{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 },
            } },
        },
    };
    const ca_der = try buildSignedP256(gpa, ca_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "constrained intermediate",
        .serial = &[_]u8{0x72},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
        .is_ca = true,
        .path_len = 0,
        .key_usage = KeyUsage.key_cert_sign,
        .name_constraints = constraints,
    });
    defer gpa.free(ca_der);
    const intermediate = try parse(ca_der);
    try std.testing.expect(intermediate.name_constraints != null);

    const good_names = [_]SubjectAltName{
        .{ .dns = "www.example.com" },
        .{ .uri = "https://api.example.com/v1" },
        .{ .ipv4 = .{ 192, 0, 2, 44 } },
        .{ .ipv6 = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } },
    };
    const good_der = try buildSignedP256(gpa, leaf_key, ca_key, .{
        .issuer_common_name = "constrained intermediate",
        .subject_common_name = "good leaf",
        .serial = &[_]u8{0x73},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .subject_alt_names = &good_names,
    });
    defer gpa.free(good_der);
    const good = try parse(good_der);
    try validateChain(&[_]Certificate{ good, intermediate, root }, &[_]Certificate{root}, now);

    const bad_cases = [_]struct {
        serial: u8,
        name: SubjectAltName,
    }{
        .{ .serial = 0x74, .name = .{ .dns = "www.other.test" } },
        .{ .serial = 0x75, .name = .{ .dns = "x.bad.example.com" } },
        .{ .serial = 0x76, .name = .{ .uri = "https://api.other.test/v1" } },
        .{ .serial = 0x77, .name = .{ .uri = "https://192.0.2.44/v1" } },
        .{ .serial = 0x78, .name = .{ .ipv4 = .{ 192, 0, 3, 1 } } },
        .{ .serial = 0x79, .name = .{ .ipv6 = .{ 0x20, 0x01, 0x0d, 0xb8, 0xde, 0xad, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } } },
    };
    for (bad_cases) |case| {
        const names = [_]SubjectAltName{case.name};
        const bad_der = try buildSignedP256(gpa, leaf_key, ca_key, .{
            .issuer_common_name = "constrained intermediate",
            .subject_common_name = "bad leaf",
            .serial = &[_]u8{case.serial},
            .not_before = "250401000000Z",
            .not_after = "250801000000Z",
            .subject_alt_names = &names,
        });
        defer gpa.free(bad_der);
        const bad = try parse(bad_der);
        try std.testing.expectError(
            error.NameConstraintsViolation,
            validateChain(&[_]Certificate{ bad, intermediate, root }, &[_]Certificate{root}, now),
        );
    }
}

test "chain validation enforces keyUsage and pathLen" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const now = try parseTime(0x17, "250601000000Z");
    const root_key = EcdsaKeyPair.generate(io);
    const ca_key = EcdsaKeyPair.generate(io);
    const leaf_key = EcdsaKeyPair.generate(io);

    const root_der = try buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "root",
        .serial = &[_]u8{0x51},
        .not_before = "200101000000Z",
        .not_after = "400101000000Z",
        .is_ca = true,
        .path_len = 1,
        .key_usage = KeyUsage.key_cert_sign,
    });
    defer gpa.free(root_der);
    const root = try parse(root_der);

    // A CA with pathLen 0 may have no intermediate CA below it.
    const ca_der = try buildSignedP256(gpa, ca_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "intermediate",
        .serial = &[_]u8{0x52},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
        .is_ca = true,
        .path_len = 0,
        .key_usage = KeyUsage.key_cert_sign,
    });
    defer gpa.free(ca_der);
    const intermediate = try parse(ca_der);

    const leaf_der = try buildSignedP256(gpa, leaf_key, ca_key, .{
        .issuer_common_name = "intermediate",
        .subject_common_name = "leaf",
        .serial = &[_]u8{0x53},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(leaf_der);
    const leaf = try parse(leaf_der);

    var good_chain = [_]Certificate{ leaf, intermediate, root };
    try validateChain(good_chain[0..], &[_]Certificate{root}, now);

    // One more CA below the pathLen 0 issuer exceeds the limit.
    const deeper_der = try buildSignedP256(gpa, ca_key, ca_key, .{
        .issuer_common_name = "intermediate",
        .subject_common_name = "deeper",
        .serial = &[_]u8{0x54},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
        .is_ca = true,
    });
    defer gpa.free(deeper_der);
    const deeper_leaf_der = try buildSignedP256(gpa, leaf_key, ca_key, .{
        .issuer_common_name = "deeper",
        .subject_common_name = "leaf2",
        .serial = &[_]u8{0x55},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
    });
    defer gpa.free(deeper_leaf_der);
    var deep_chain = [_]Certificate{
        try parse(deeper_leaf_der),
        try parse(deeper_der),
        intermediate,
        root,
    };
    try std.testing.expectError(
        error.PathLengthExceeded,
        validateChain(deep_chain[0..], &[_]Certificate{root}, now),
    );

    // A CA whose keyUsage lacks keyCertSign cannot issue.
    const bad_ca_der = try buildSignedP256(gpa, ca_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "bad",
        .serial = &[_]u8{0x56},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
        .is_ca = true,
        .key_usage = KeyUsage.crl_sign,
    });
    defer gpa.free(bad_ca_der);
    const bad_leaf_der = try buildSignedP256(gpa, leaf_key, ca_key, .{
        .issuer_common_name = "bad",
        .subject_common_name = "bad leaf",
        .serial = &[_]u8{0x57},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
    });
    defer gpa.free(bad_leaf_der);
    var bad_chain = [_]Certificate{ try parse(bad_leaf_der), try parse(bad_ca_der) };
    try std.testing.expectError(
        error.KeyUsageViolation,
        validateChain(bad_chain[0..], &[_]Certificate{root}, now),
    );

    // A leaf that only allows key encipherment cannot sign a handshake.
    const enc_leaf_der = try buildSignedP256(gpa, leaf_key, ca_key, .{
        .issuer_common_name = "intermediate",
        .subject_common_name = "enc leaf",
        .serial = &[_]u8{0x58},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
        .key_usage = KeyUsage.key_encipherment,
    });
    defer gpa.free(enc_leaf_der);
    var enc_chain = [_]Certificate{ try parse(enc_leaf_der), intermediate, root };
    try std.testing.expectError(
        error.KeyUsageViolation,
        validateChain(enc_chain[0..], &[_]Certificate{root}, now),
    );
}

test "CRL validation rejects a revoked serial" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const now = try parseTime(0x17, "250601000000Z");
    const root_key = EcdsaKeyPair.generate(io);
    const leaf_key = EcdsaKeyPair.generate(io);

    const root_der = try buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "root",
        .serial = &[_]u8{0x61},
        .not_before = "200101000000Z",
        .not_after = "400101000000Z",
        .is_ca = true,
        .key_usage = KeyUsage.key_cert_sign | KeyUsage.crl_sign,
    });
    defer gpa.free(root_der);
    const root = try parse(root_der);

    const revoked_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "revoked",
        .serial = &[_]u8{0x62},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(revoked_der);
    const revoked_leaf = try parse(revoked_der);

    const good_der = try buildSignedP256(gpa, EcdsaKeyPair.generate(io), root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "good",
        .serial = &[_]u8{0x63},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(good_der);
    const good_leaf = try parse(good_der);

    const entries = [_]CrlEntry{
        .{ .serial = &[_]u8{0x62}, .revocation_time = "250501000000Z" },
    };
    const crl_der = try buildCrl(
        gpa,
        root_key,
        "root",
        "250501000000Z",
        "250701000000Z",
        &entries,
    );
    defer gpa.free(crl_der);

    var crl = try parseCrl(gpa, crl_der);
    defer crl.deinit(gpa);
    try std.testing.expectEqualStrings("root", crl.issuer_common_name);
    try std.testing.expectEqual(@as(usize, 1), crl.revoked.len);
    try std.testing.expect(crl.covers(now));
    try std.testing.expect(crl.isRevoked(&[_]u8{0x62}) != null);
    try std.testing.expect(crl.isRevoked(&[_]u8{0x63}) == null);

    try std.testing.expectError(
        error.Revoked,
        validateChainWithCrl(&[_]Certificate{revoked_leaf}, &[_]Certificate{root}, now, crl),
    );
    try validateChainWithCrl(&[_]Certificate{good_leaf}, &[_]Certificate{root}, now, crl);

    // An expired CRL is not usable.
    const stale_der = try buildCrl(
        gpa,
        root_key,
        "root",
        "250401000000Z",
        "250501000000Z",
        &entries,
    );
    defer gpa.free(stale_der);
    var stale = try parseCrl(gpa, stale_der);
    defer stale.deinit(gpa);
    try std.testing.expectError(
        error.CrlExpired,
        validateChainWithCrl(&[_]Certificate{good_leaf}, &[_]Certificate{root}, now, stale),
    );

    // A CRL whose issuer is not in the chain cannot be verified.
    const foreign_der = try buildCrl(
        gpa,
        root_key,
        "nobody",
        "250501000000Z",
        "250701000000Z",
        &entries,
    );
    defer gpa.free(foreign_der);
    var foreign = try parseCrl(gpa, foreign_der);
    defer foreign.deinit(gpa);
    try std.testing.expectError(
        error.CrlNameMismatch,
        validateChainWithCrl(&[_]Certificate{good_leaf}, &[_]Certificate{root}, now, foreign),
    );

    // Corrupting the CRL signature is detected.
    const tampered = try gpa.dupe(u8, crl_der);
    defer gpa.free(tampered);
    tampered[crl_der.len - 1] ^= 0x01;
    var bad = try parseCrl(gpa, tampered);
    defer bad.deinit(gpa);
    try std.testing.expectError(
        error.BadSignature,
        validateChainWithCrl(&[_]Certificate{good_leaf}, &[_]Certificate{root}, now, bad),
    );
}

test "OCSP basic responses verify status, CertID and freshness" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root_key = EcdsaKeyPair.generate(io);
    const leaf_key = EcdsaKeyPair.generate(io);
    const now = try parseTime(0x18, "20250601000000Z");

    const root_der = try buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "ocsp root",
        .subject_common_name = "ocsp root",
        .serial = &[_]u8{0x80},
        .not_before = "200101000000Z",
        .not_after = "400101000000Z",
        .is_ca = true,
        .key_usage = KeyUsage.key_cert_sign,
    });
    defer gpa.free(root_der);
    const root = try parse(root_der);

    const good_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "ocsp root",
        .subject_common_name = "good",
        .serial = &[_]u8{0x81},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(good_der);
    const good = try parse(good_der);

    const revoked_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "ocsp root",
        .subject_common_name = "revoked",
        .serial = &[_]u8{0x82},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(revoked_der);
    const revoked = try parse(revoked_der);

    const unknown_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "ocsp root",
        .subject_common_name = "unknown",
        .serial = &[_]u8{0x83},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(unknown_der);
    const unknown = try parse(unknown_der);

    const other_der = try buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "ocsp root",
        .subject_common_name = "other",
        .serial = &[_]u8{0x84},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(other_der);
    const other = try parse(other_der);

    const single_responses = [_]OcspSingleResponseInput{
        .{
            .serial = &[_]u8{0x81},
            .status = .good,
            .this_update = "20250601000000Z",
            .next_update = "20250701000000Z",
        },
        .{
            .serial = &[_]u8{0x82},
            .status = .revoked,
            .revocation_time = "20250520000000Z",
            .this_update = "20250601000000Z",
            .next_update = "20250701000000Z",
        },
        .{
            .serial = &[_]u8{0x83},
            .status = .unknown,
            .this_update = "20250601000000Z",
        },
    };

    const algorithms = [_]OcspHashAlgorithm{ .sha1, .sha256 };
    for (algorithms) |algorithm| {
        const ocsp_der = try buildBasicOcspResponse(gpa, root_key, root, .{
            .hash_algorithm = algorithm,
            .produced_at = "20250601000000Z",
            .responses = &single_responses,
        });
        defer gpa.free(ocsp_der);

        var response = try parseOcspResponse(gpa, ocsp_der);
        defer response.deinit(gpa);
        try std.testing.expectEqual(OcspResponseStatus.successful, response.status);
        const basic = response.basic orelse return error.TestUnexpectedResult;
        try std.testing.expect(basic.verifySignedBy(root));
        try std.testing.expectEqual(@as(usize, 3), basic.responses.len);

        const good_result = try response.verifyForCertificate(good, root, now);
        try std.testing.expectEqual(OcspCertStatus.good, good_result.status);
        try std.testing.expect(good_result.revocation_time == null);

        const revoked_result = try response.verifyForCertificate(revoked, root, now);
        try std.testing.expectEqual(OcspCertStatus.revoked, revoked_result.status);
        try std.testing.expectEqual(
            try parseTime(0x18, "20250520000000Z"),
            revoked_result.revocation_time.?,
        );

        const unknown_result = try response.verifyForCertificate(unknown, root, now);
        try std.testing.expectEqual(OcspCertStatus.unknown, unknown_result.status);
        try std.testing.expect(unknown_result.next_update == null);

        try std.testing.expectError(
            error.OcspCertIdMismatch,
            response.verifyForCertificate(other, root, now),
        );
        try std.testing.expectError(
            error.OcspNotYetValid,
            response.verifyForCertificate(good, root, now - 1000),
        );
        try std.testing.expectError(
            error.OcspExpired,
            response.verifyForCertificate(good, root, now + 40 * std.time.s_per_day),
        );

        const tampered = try gpa.dupe(u8, ocsp_der);
        defer gpa.free(tampered);
        tampered[ocsp_der.len - 1] ^= 0x01;
        var bad_response = try parseOcspResponse(gpa, tampered);
        defer bad_response.deinit(gpa);
        try std.testing.expectError(
            error.OcspSignatureInvalid,
            bad_response.verifyForCertificate(good, root, now),
        );

        var prefix: usize = 0;
        while (prefix < ocsp_der.len) : (prefix += 1) {
            if (parseOcspResponse(gpa, ocsp_der[0..prefix])) |parsed| {
                var value = parsed;
                value.deinit(gpa);
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }

    var try_later = try parseOcspResponse(gpa, &[_]u8{ 0x30, 0x03, 0x0A, 0x01, 0x03 });
    defer try_later.deinit(gpa);
    try std.testing.expectEqual(OcspResponseStatus.try_later, try_later.status);
    try std.testing.expect(try_later.basic == null);
    try std.testing.expectError(
        error.UnsuccessfulOcspResponse,
        try_later.verifyForCertificate(good, root, now),
    );
}

test "indirect delta CRLs merge base revocation state" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root_key = EcdsaKeyPair.generate(io);
    const intermediate_key = EcdsaKeyPair.generate(io);
    const leaf_key = EcdsaKeyPair.generate(io);
    const now = try parseTime(0x17, "250601000000Z");

    const root_der = try buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "root",
        .serial = &[_]u8{0x90},
        .not_before = "200101000000Z",
        .not_after = "400101000000Z",
        .is_ca = true,
        .path_len = 1,
        .key_usage = KeyUsage.key_cert_sign | KeyUsage.crl_sign,
    });
    defer gpa.free(root_der);
    const root = try parse(root_der);

    const intermediate_der = try buildSignedP256(gpa, intermediate_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "intermediate",
        .serial = &[_]u8{0x91},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
        .is_ca = true,
        .path_len = 0,
        .key_usage = KeyUsage.key_cert_sign,
    });
    defer gpa.free(intermediate_der);
    const intermediate = try parse(intermediate_der);

    const leaf_a_der = try buildSignedP256(gpa, leaf_key, intermediate_key, .{
        .issuer_common_name = "intermediate",
        .subject_common_name = "leaf a",
        .serial = &[_]u8{0x92},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(leaf_a_der);
    const leaf_a = try parse(leaf_a_der);

    const leaf_b_der = try buildSignedP256(gpa, leaf_key, intermediate_key, .{
        .issuer_common_name = "intermediate",
        .subject_common_name = "leaf b",
        .serial = &[_]u8{0x93},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(leaf_b_der);
    const leaf_b = try parse(leaf_b_der);

    const chain_a = [_]Certificate{ leaf_a, intermediate, root };
    const chain_b = [_]Certificate{ leaf_b, intermediate, root };
    const roots = [_]Certificate{root};

    const base_entries = [_]CrlEntry{.{
        .serial = &[_]u8{0x92},
        .revocation_time = "250520000000Z",
        .certificate_issuer_common_name = "intermediate",
        .reason = 1,
    }};
    const base_der = try buildCrlWithOptions(gpa, root_key, .{
        .issuer_common_name = "root",
        .this_update = "250501000000Z",
        .next_update = "250701000000Z",
        .entries = &base_entries,
        .crl_number = &[_]u8{0x01},
        .indirect_crl = true,
    });
    defer gpa.free(base_der);
    var base_crl = try parseCrl(gpa, base_der);
    defer base_crl.deinit(gpa);

    try std.testing.expect(base_crl.indirect_crl);
    try std.testing.expect(base_crl.issuing_distribution_point != null);
    try std.testing.expectEqual(@as(?u8, 1), base_crl.revoked[0].reason);
    try std.testing.expect(base_crl.revoked[0].certificate_issuer != null);
    try std.testing.expectEqualSlices(u8, intermediate.subject_name, base_crl.revoked[0].certificate_issuer.?);
    try std.testing.expectError(
        error.Revoked,
        validateChainWithCrl(&chain_a, &roots, now, base_crl),
    );

    const delta_entries = [_]CrlEntry{
        .{
            .serial = &[_]u8{0x92},
            .revocation_time = "250525000000Z",
            .certificate_issuer_common_name = "intermediate",
            .reason = 8, // removeFromCRL
        },
        .{
            .serial = &[_]u8{0x93},
            .revocation_time = "250526000000Z",
            .certificate_issuer_common_name = "intermediate",
            .reason = 1,
        },
    };
    const delta_der = try buildCrlWithOptions(gpa, root_key, .{
        .issuer_common_name = "root",
        .this_update = "250527000000Z",
        .next_update = "250701000000Z",
        .entries = &delta_entries,
        .crl_number = &[_]u8{0x02},
        .base_crl_number = &[_]u8{0x01},
        .indirect_crl = true,
    });
    defer gpa.free(delta_der);
    var delta_crl = try parseCrl(gpa, delta_der);
    defer delta_crl.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x02}, delta_crl.crl_number.?);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x01}, delta_crl.base_crl_number.?);
    try std.testing.expectEqual(@as(?u8, 8), delta_crl.revoked[0].reason);

    try std.testing.expectError(
        error.DeltaCrlRequiresBase,
        validateChainWithCrl(&chain_a, &roots, now, delta_crl),
    );
    try validateChainWithCrlAndDelta(&chain_a, &roots, now, base_crl, delta_crl);
    try std.testing.expectError(
        error.Revoked,
        validateChainWithCrlAndDelta(&chain_b, &roots, now, base_crl, delta_crl),
    );

    const wrong_number_der = try buildCrlWithOptions(gpa, root_key, .{
        .issuer_common_name = "root",
        .this_update = "250527000000Z",
        .next_update = "250701000000Z",
        .entries = &delta_entries,
        .crl_number = &[_]u8{0x02},
        .base_crl_number = &[_]u8{0x03},
        .indirect_crl = true,
    });
    defer gpa.free(wrong_number_der);
    var wrong_number = try parseCrl(gpa, wrong_number_der);
    defer wrong_number.deinit(gpa);
    try std.testing.expectError(
        error.CrlNumberMismatch,
        validateChainWithCrlAndDelta(&chain_a, &roots, now, base_crl, wrong_number),
    );

    const direct_base_der = try buildCrlWithOptions(gpa, root_key, .{
        .issuer_common_name = "root",
        .this_update = "250501000000Z",
        .next_update = "250701000000Z",
        .crl_number = &[_]u8{0x01},
    });
    defer gpa.free(direct_base_der);
    var direct_base = try parseCrl(gpa, direct_base_der);
    defer direct_base.deinit(gpa);
    try std.testing.expectError(
        error.CrlScopeMismatch,
        validateChainWithCrlAndDelta(&chain_a, &roots, now, direct_base, delta_crl),
    );

    const tampered = try gpa.dupe(u8, delta_der);
    defer gpa.free(tampered);
    tampered[delta_der.len - 1] ^= 0x01;
    var bad_delta = try parseCrl(gpa, tampered);
    defer bad_delta.deinit(gpa);
    try std.testing.expectError(
        error.BadSignature,
        validateChainWithCrlAndDelta(&chain_a, &roots, now, base_crl, bad_delta),
    );
}
