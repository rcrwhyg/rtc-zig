//! DTLS client authentication: CertificateVerify over the handshake transcript.
//!
//! After the server proves its key with ServerKeyExchange, a client that sends
//! a certificate must prove ownership of it with CertificateVerify (TLS 1.2
//! section 7.4.8). The message carries a signature over SHA-256 of every
//! handshake message so far:
//!
//!   transcript = ClientHello || ServerHello || ... (12-byte DTLS headers)
//!   digest     = SHA-256(transcript)
//!   body       = hash_algorithm(1) || signature_algorithm(1) || length(2) || DER
//!
//! This lesson builds the certificate from `rtc/x509.zig`, signs the digest
//! with the certificate key, and verifies it after extracting that key from
//! the certificate DER again.
//!
//!   rtc-zig run ch07/17_dtls_verify

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const dtls = @import("../../rtc/dtls.zig");
const x509 = @import("../../rtc/x509.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;
    const client_key = x509.EcdsaKeyPair.generate(ctx.io);
    const server_key = x509.EcdsaKeyPair.generate(ctx.io);

    // --- Client certificate ----------------------------------------------
    const client_der = try x509.buildSelfSignedP256(
        gpa,
        client_key,
        "client.rtc-zig",
        &[_]u8{0x02},
        "250101000000Z",
        "350101000000Z",
    );
    defer gpa.free(client_der);
    const client_certificate = try x509.parse(client_der);

    // --- Handshake transcript so far -------------------------------------
    var client_random: [32]u8 = undefined;
    ctx.io.random(&client_random);
    var server_random: [32]u8 = undefined;
    ctx.io.random(&server_random);

    const suites = [_]u16{dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256};
    const hello_body = try dtls.buildClientHello(gpa, .{
        .random = client_random,
        .cipher_suites = &suites,
    });
    defer gpa.free(hello_body);
    const client_hello = try dtls.buildHandshake(gpa, dtls.handshake_type.client_hello, 0, hello_body);
    defer gpa.free(client_hello);

    const server_hello_body = try dtls.buildServerHello(gpa, .{
        .random = server_random,
        .cipher_suite = dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256,
    });
    defer gpa.free(server_hello_body);
    const server_hello = try dtls.buildHandshake(gpa, dtls.handshake_type.server_hello, 1, server_hello_body);
    defer gpa.free(server_hello);

    var transcript = dtls.Transcript.init();
    transcript.add(client_hello);
    transcript.add(server_hello);
    const digest = transcript.digest();

    try ctx.stdout.print(
        "cert   : client CN=\"{s}\", {d} B DER\n",
        .{ client_certificate.common_name, client_der.len },
    );
    try ctx.stdout.print(
        "trans  : {d} B handshake, SHA-256 ",
        .{client_hello.len + server_hello.len},
    );
    try writeHex(ctx.stdout, digest[0..8]);
    try ctx.stdout.writeAll("...\n");

    // --- Build, parse and verify ------------------------------------------
    const body = try dtls.buildCertificateVerify(gpa, client_key, &digest);
    defer gpa.free(body);

    var verify = try dtls.parseCertificateVerify(gpa, body);
    defer verify.deinit(gpa);

    const valid = dtls.verifyCertificateVerify(
        &verify,
        client_certificate.public_key,
        &digest,
    );
    try ctx.stdout.print(
        "verify : body {d} B (algorithm {d}/{d}, signature {d} B) -> {s}\n",
        .{
            body.len,
            verify.hash_algorithm,
            verify.signature_algorithm,
            verify.signature.len,
            yesNo(valid),
        },
    );

    // --- Negative cases ---------------------------------------------------
    var other_digest = digest;
    other_digest[0] ^= 0x01;
    const wrong_transcript = dtls.verifyCertificateVerify(
        &verify,
        client_certificate.public_key,
        &other_digest,
    );

    const wrong_certificate = dtls.verifyCertificateVerify(
        &verify,
        server_key.public_key,
        &digest,
    );

    try ctx.stdout.print(
        "reject : other transcript={s}, other certificate key={s}\n",
        .{ yesNo(wrong_transcript), yesNo(wrong_certificate) },
    );

    // A different transcript produces a different, still valid signature.
    var second = dtls.Transcript.init();
    second.add(client_hello);
    const second_digest = second.digest();
    const second_body = try dtls.buildCertificateVerify(gpa, client_key, &second_digest);
    defer gpa.free(second_body);
    var second_verify = try dtls.parseCertificateVerify(gpa, second_body);
    defer second_verify.deinit(gpa);

    try ctx.stdout.print(
        "second : different transcript signs and verifies independently: {s}\n",
        .{yesNo(dtls.verifyCertificateVerify(&second_verify, client_certificate.public_key, &second_digest))},
    );
}

fn writeHex(writer: *std.Io.Writer, data: []const u8) !void {
    for (data) |byte| try writer.print("{x:0>2}", .{byte});
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Sign the DTLS handshake transcript hash with a client certificate key.
        \\
        \\Usage:
        \\  rtc-zig run ch07/17_dtls_verify
        \\
    );
}

test "lesson CertificateVerify binds the transcript and the certificate" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const client_key = x509.EcdsaKeyPair.generate(io);
    const der = try x509.buildSelfSignedP256(
        gpa,
        client_key,
        "client.rtc-zig",
        &[_]u8{0x09},
        "250101000000Z",
        "350101000000Z",
    );
    defer gpa.free(der);
    const certificate = try x509.parse(der);

    var transcript = dtls.Transcript.init();
    const message = try dtls.buildHandshake(gpa, dtls.handshake_type.client_hello, 0, "hello");
    defer gpa.free(message);
    transcript.add(message);
    const digest = transcript.digest();

    const body = try dtls.buildCertificateVerify(gpa, client_key, &digest);
    defer gpa.free(body);
    var verify = try dtls.parseCertificateVerify(gpa, body);
    defer verify.deinit(gpa);

    try std.testing.expect(dtls.verifyCertificateVerify(&verify, certificate.public_key, &digest));
}
