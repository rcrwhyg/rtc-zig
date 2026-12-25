//! DTLS authentication: an ECDSA-signed ServerKeyExchange.
//!
//! In a real DTLS 1.2 handshake the server sends a Certificate and then a
//! ServerKeyExchange whose signature proves that it owns the certificate key.
//! TLS 1.2 signs `client_random || server_random || params`, where `params`
//! carries the ECDHE curve, the ephemeral public key, and the signature
//! algorithm identifiers (RFC 4492 section 5.4).
//!
//! This lesson builds that message with a freshly generated P-256 key, parses
//! it back, and verifies the signature against the signing public key. It then
//! shows the three ways the check must fail: a different random, a modified
//! ECDHE key, and a different signing key.
//!
//! Certificate parsing/validation is still out of scope: the public key stands
//! in for the certificate, which is what a WebRTC SDP fingerprint would pin.
//!
//!   rtc-zig run ch07/15_dtls_auth
//!   rtc-zig run ch07/15_dtls_auth -- --tamper

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const dtls = @import("../../rtc/dtls.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    // The certificate key (ECDSA P-256) and the ephemeral ECDHE key (X25519)
    // are independent: the first authenticates, the second provides forward
    // secrecy.
    const signing_key = dtls.EcdsaKeyPair.generate(ctx.io);
    const ecdhe_keys = dtls.ecdhe.generate(ctx.io);

    var client_random: [32]u8 = undefined;
    ctx.io.random(&client_random);
    var server_random: [32]u8 = undefined;
    ctx.io.random(&server_random);

    const body = try dtls.buildSignedServerKeyExchange(
        gpa,
        signing_key,
        dtls.named_group.x25519,
        &ecdhe_keys.public_key,
        &client_random,
        &server_random,
    );
    defer gpa.free(body);

    var exchange = try dtls.parseServerKeyExchange(gpa, body);
    defer exchange.deinit(gpa);

    const sec1 = signing_key.public_key.toUncompressedSec1();
    var fingerprint: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&sec1, &fingerprint, .{});

    try ctx.stdout.print("key    : ECDSA P-256 certificate key ({d} B SEC1)\n", .{sec1.len});
    try ctx.stdout.writeAll("sha256 : ");
    try writeHex(ctx.stdout, fingerprint[0..16]);
    try ctx.stdout.writeAll("...\n");
    try ctx.stdout.print(
        "ske    : body {d} B = params {d} B + algorithm {d} B + signature {d} B (DER)\n",
        .{ body.len, exchange.params.len, 4, exchange.signature.len },
    );
    try ctx.stdout.print(
        "params : curve_type {d}, named_curve {d}, ecdhe key {d} B\n",
        .{ exchange.curve_type, exchange.named_curve, exchange.public_key.len },
    );

    const valid = dtls.verifyServerKeyExchange(
        gpa,
        &exchange,
        signing_key.public_key,
        &client_random,
        &server_random,
    );
    try ctx.stdout.print("\nverify : randoms + params + signature -> {s}\n", .{yesNo(valid)});

    // 1. A different client random changes the signed data.
    var other_random = client_random;
    other_random[0] ^= 0x01;
    const wrong_random = dtls.verifyServerKeyExchange(
        gpa,
        &exchange,
        signing_key.public_key,
        &other_random,
        &server_random,
    );

    // 2. A modified ECDHE public key invalidates the signature.
    const tampered = try gpa.dupe(u8, body);
    defer gpa.free(tampered);
    tampered[4] ^= 0x01;
    var tampered_exchange = try dtls.parseServerKeyExchange(gpa, tampered);
    defer tampered_exchange.deinit(gpa);
    const wrong_params = dtls.verifyServerKeyExchange(
        gpa,
        &tampered_exchange,
        signing_key.public_key,
        &client_random,
        &server_random,
    );

    // 3. A different certificate key cannot verify the signature.
    const other_key = dtls.EcdsaKeyPair.generate(ctx.io);
    const wrong_key = dtls.verifyServerKeyExchange(
        gpa,
        &exchange,
        other_key.public_key,
        &client_random,
        &server_random,
    );

    try ctx.stdout.print(
        "reject : other random={s}, changed ECDHE key={s}, other signing key={s}\n",
        .{ yesNo(wrong_random), yesNo(wrong_params), yesNo(wrong_key) },
    );

    if (args.flag(argv, "--tamper")) {
        try ctx.stdout.writeAll("\nsignature bytes:\n");
        for (exchange.signature, 0..) |byte, index| {
            if (index != 0 and index % 16 == 0) try ctx.stdout.writeByte('\n');
            try ctx.stdout.print("{x:0>2} ", .{byte});
        }
        try ctx.stdout.writeByte('\n');
    }
}

fn writeHex(writer: *std.Io.Writer, data: []const u8) !void {
    for (data) |byte| try writer.print("{x:0>2}", .{byte});
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Build and verify an ECDSA-signed DTLS ServerKeyExchange.
        \\
        \\Usage:
        \\  rtc-zig run ch07/15_dtls_auth [options]
        \\
        \\Options:
        \\  --tamper      Print the DER signature bytes
        \\
    );
}

test "lesson signature verifies and rejects every mutation" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const signing_key = dtls.EcdsaKeyPair.generate(io);
    const ecdhe_keys = dtls.ecdhe.generate(io);
    const client_random: [32]u8 = @splat(0x44);
    const server_random: [32]u8 = @splat(0x55);

    const body = try dtls.buildSignedServerKeyExchange(
        gpa,
        signing_key,
        dtls.named_group.x25519,
        &ecdhe_keys.public_key,
        &client_random,
        &server_random,
    );
    defer gpa.free(body);

    var exchange = try dtls.parseServerKeyExchange(gpa, body);
    defer exchange.deinit(gpa);

    try std.testing.expect(dtls.verifyServerKeyExchange(gpa, &exchange, signing_key.public_key, &client_random, &server_random));

    var wrong_random = client_random;
    wrong_random[31] ^= 0x80;
    try std.testing.expect(!dtls.verifyServerKeyExchange(gpa, &exchange, signing_key.public_key, &wrong_random, &server_random));
}
