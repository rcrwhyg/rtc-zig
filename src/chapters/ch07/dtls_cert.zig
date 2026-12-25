//! DTLS certificate chain: a self-signed P-256 certificate, the Certificate
//! message, and the ServerKeyExchange signature verified with the key that was
//! extracted from the certificate.
//!
//! The certificate is built by `rtc/x509.zig` (minimal DER, no extensions) and
//! parsed back to recover the SubjectPublicKeyInfo. The extracted key then
//! verifies a fresh ServerKeyExchange, which closes the authentication chain
//! that `ch07/15_dtls_auth` left open.
//!
//!   rtc-zig run ch07/16_dtls_cert
//!   rtc-zig run ch07/16_dtls_cert -- --out cert.der
//!
//! The `--out` file is a DER certificate; inspect it with
//! `openssl x509 -inform DER -in cert.der -text -noout`.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const dtls = @import("../../rtc/dtls.zig");
const x509 = @import("../../rtc/x509.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;
    const key_pair = x509.EcdsaKeyPair.generate(ctx.io);

    // --- Build and parse a self-signed certificate ------------------------
    const der = try x509.buildSelfSignedP256(
        gpa,
        key_pair,
        "rtc-zig",
        &[_]u8{0x01},
        "250101000000Z",
        "350101000000Z",
    );
    defer gpa.free(der);

    const certificate = try x509.parse(der);
    const sec1 = certificate.public_key.toUncompressedSec1();
    var fingerprint: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&sec1, &fingerprint, .{});

    try ctx.stdout.print("cert   : {d} B DER, subject CN=\"{s}\"\n", .{
        der.len,
        certificate.common_name,
    });
    try ctx.stdout.writeAll("sha256 : ");
    try writeHex(ctx.stdout, fingerprint[0..16]);
    try ctx.stdout.writeAll("...\n");
    try ctx.stdout.print("self   : self-signature verifies: {s}\n", .{
        yesNo(certificate.verify()),
    });

    // --- Certificate message framing -------------------------------------
    const parts = [_][]const u8{der};
    const message = try dtls.buildCertificateMessage(gpa, &parts);
    defer gpa.free(message);

    const parsed = try dtls.parseCertificateMessage(gpa, message);
    defer dtls.deinitCertificateMessage(gpa, parsed);
    try ctx.stdout.print(
        "message: Certificate body {d} B, {d} certificate(s), round trip: {s}\n",
        .{ message.len, parsed.len, yesNo(std.mem.eql(u8, parsed[0], der)) },
    );

    // --- Use the extracted key to verify a ServerKeyExchange --------------
    const ecdhe_keys = dtls.ecdhe.generate(ctx.io);
    var client_random: [32]u8 = undefined;
    ctx.io.random(&client_random);
    var server_random: [32]u8 = undefined;
    ctx.io.random(&server_random);

    const ske = try dtls.buildSignedServerKeyExchange(
        gpa,
        key_pair,
        dtls.named_group.x25519,
        &ecdhe_keys.public_key,
        &client_random,
        &server_random,
    );
    defer gpa.free(ske);

    var exchange = try dtls.parseServerKeyExchange(gpa, ske);
    defer exchange.deinit(gpa);

    const verified = dtls.verifyServerKeyExchange(
        gpa,
        &exchange,
        certificate.public_key,
        &client_random,
        &server_random,
    );
    try ctx.stdout.print(
        "chain  : certificate key verifies ServerKeyExchange: {s}\n",
        .{yesNo(verified)},
    );

    // --- Negative cases ---------------------------------------------------
    const other_key = x509.EcdsaKeyPair.generate(ctx.io);
    const wrong_key = dtls.verifyServerKeyExchange(
        gpa,
        &exchange,
        other_key.public_key,
        &client_random,
        &server_random,
    );

    const tampered = try gpa.dupe(u8, der);
    defer gpa.free(tampered);
    const position = std.mem.indexOf(u8, tampered, "rtc-zig").?;
    tampered[position] ^= 0x01;
    const tampered_certificate = try x509.parse(tampered);

    try ctx.stdout.print(
        "reject : other certificate key={s}, tampered TBS self-signature={s}\n",
        .{
            yesNo(wrong_key),
            yesNo(tampered_certificate.verify()),
        },
    );

    if (args.value(argv, "--out")) |path| {
        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = der }) catch |err| {
            try ctx.stdout.print("cannot write '{s}': {s}\n", .{ path, @errorName(err) });
            return;
        };
        try ctx.stdout.print("wrote  : {s} ({d} bytes, DER)\n", .{ path, der.len });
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
        \\Build a self-signed P-256 certificate, frame it as a DTLS Certificate
        \\message and verify a ServerKeyExchange with the extracted key.
        \\
        \\Usage:
        \\  rtc-zig run ch07/16_dtls_cert [options]
        \\
        \\Options:
        \\  --out <path>   Write the DER certificate for inspection
        \\
    );
}

test "lesson certificate key verifies a ServerKeyExchange" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const key_pair = x509.EcdsaKeyPair.generate(io);
    const der = try x509.buildSelfSignedP256(
        gpa,
        key_pair,
        "rtc-zig",
        &[_]u8{0x05},
        "250101000000Z",
        "350101000000Z",
    );
    defer gpa.free(der);

    const certificate = try x509.parse(der);
    try std.testing.expect(certificate.verify());

    const ecdhe_keys = dtls.ecdhe.generate(io);
    const client_random: [32]u8 = @splat(0x66);
    const server_random: [32]u8 = @splat(0x77);
    const ske = try dtls.buildSignedServerKeyExchange(
        gpa,
        key_pair,
        dtls.named_group.x25519,
        &ecdhe_keys.public_key,
        &client_random,
        &server_random,
    );
    defer gpa.free(ske);

    var exchange = try dtls.parseServerKeyExchange(gpa, ske);
    defer exchange.deinit(gpa);

    try std.testing.expect(dtls.verifyServerKeyExchange(
        gpa,
        &exchange,
        certificate.public_key,
        &client_random,
        &server_random,
    ));
}
