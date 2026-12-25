//! Runtime trust checks for the OpenH264 DLL.
//!
//! The Windows decoder only accepts the pinned x64 OpenH264 2.0.0 binary
//! distributed with this repository (or an exact byte-for-byte copy at an
//! explicit path). The C bridge receives a canonical absolute path so Windows
//! DLL search-path rules cannot resolve a bare file name from the current
//! directory or `PATH`.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// SHA-256 of `third_party/openh264/win64/openh264-4.dll`.
pub const trusted_sha256 = "f4433e6f54c5168dfd5838f6adcde515aeaa4a3326a0e5f6b47e8304f0e6f369";

/// Upper bound before hashing; the pinned DLL is about 6.8 MiB.
pub const max_binary_bytes: usize = 16 * 1024 * 1024;

/// Compares a SHA-256 digest without requiring a hex encoder dependency.
pub fn matchesSha256Hex(bytes: []const u8, expected_hex: []const u8) bool {
    if (expected_hex.len != 64) return false;
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, expected_hex) catch return false;
    var actual: [32]u8 = undefined;
    Sha256.hash(bytes, &actual, .{});
    return std.mem.eql(u8, &actual, &expected);
}

pub fn isTrustedDll(bytes: []const u8) bool {
    return matchesSha256Hex(bytes, trusted_sha256);
}

test "SHA-256 comparison matches a standard vector" {
    try std.testing.expect(matchesSha256Hex(
        "abc",
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    ));
    try std.testing.expect(!matchesSha256Hex("abc", trusted_sha256));
    try std.testing.expect(!isTrustedDll("not the OpenH264 binary"));
    try std.testing.expect(!matchesSha256Hex("abc", "00"));
    var malformed: [64]u8 = @splat('0');
    malformed[0] = 'z';
    malformed[1] = 'z';
    try std.testing.expect(!matchesSha256Hex("abc", &malformed));
}
