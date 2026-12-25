//! X.509 chain validation: a CA root, a leaf it signed, and the checks a
//! verifier has to make.
//!
//! `ch07/16_dtls_cert` only pinned one self-signed certificate, which is what a
//! WebRTC SDP fingerprint does. Real DTLS deployments send a chain, so this
//! lesson:
//!
//!   1. builds a self-signed P-256 root with `basicConstraints: CA`;
//!   2. signs a leaf certificate with the root key;
//!   3. frames both as a DTLS Certificate message;
//!   4. runs `x509.validateChain` at a fixed time and shows the four
//!      independent checks: validity, CA bit, issuer/subject name, signature;
//!   5. rejects an expired leaf, a name mismatch, a non-CA issuer, an
//!      untrusted root and a corrupted signature.
//!
//!   rtc-zig run ch07/19_dtls_chain
//!   rtc-zig run ch07/19_dtls_chain -- --out chain
//!
//! `--out chain` writes `chain-root.der` and `chain-leaf.der`; inspect them
//! with `openssl x509 -inform DER -in chain-root.der -text -noout`.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const dtls = @import("../../rtc/dtls.zig");
const x509 = @import("../../rtc/x509.zig");

/// 2025-06-01T00:00:00Z, between the validity windows used below.
const now_text = "250601000000Z";

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;
    const root_key = x509.EcdsaKeyPair.generate(ctx.io);
    const leaf_key = x509.EcdsaKeyPair.generate(ctx.io);
    const now = try x509.parseTime(0x17, now_text);

    try ctx.stdout.print("time   : now {d} ({s})\n", .{ now, "2025-06-01T00:00:00Z" });

    // --- Root CA ----------------------------------------------------------
    const root_der = try x509.buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "rtc-zig root",
        .serial = &[_]u8{0x01},
        .not_before = "250101000000Z",
        .not_after = "350101000000Z",
        .is_ca = true,
        .path_len = 1,
        .key_usage = x509.KeyUsage.key_cert_sign | x509.KeyUsage.crl_sign,
    });
    defer gpa.free(root_der);
    const root = try x509.parse(root_der);
    try showCertificate(ctx, "root   ", root_der.len, root);

    // --- Leaf signed by the root -----------------------------------------
    const dns_names = [_][]const u8{ "rtc-zig.test", "*.example.com" };
    const leaf_der = try x509.buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "rtc-zig leaf",
        .serial = &[_]u8{0x02},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .key_usage = x509.KeyUsage.digital_signature,
        .dns_names = &dns_names,
    });
    defer gpa.free(leaf_der);
    const leaf = try x509.parse(leaf_der);
    try showCertificate(ctx, "leaf   ", leaf_der.len, leaf);
    try ctx.stdout.print(
        "san    : rtc-zig.test={s} a.example.com={s} a.b.example.com={s}\n",
        .{
            yesNo(leaf.matchesHost("rtc-zig.test")),
            yesNo(leaf.matchesHost("a.example.com")),
            yesNo(leaf.matchesHost("a.b.example.com")),
        },
    );

    // --- OCSP basic responses signed by the issuer ------------------------
    const good_ocsp_item = [_]x509.OcspSingleResponseInput{.{
        .serial = leaf.serial,
        .status = .good,
        .this_update = "20250501000000Z",
        .next_update = "20250701000000Z",
    }};
    const good_ocsp_der = try x509.buildBasicOcspResponse(gpa, root_key, root, .{
        .produced_at = "20250501000000Z",
        .responses = &good_ocsp_item,
    });
    defer gpa.free(good_ocsp_der);
    var good_ocsp = try x509.parseOcspResponse(gpa, good_ocsp_der);
    defer good_ocsp.deinit(gpa);
    const good_status = try good_ocsp.verifyForCertificate(leaf, root, now);

    const revoked_ocsp_item = [_]x509.OcspSingleResponseInput{.{
        .serial = leaf.serial,
        .status = .revoked,
        .revocation_time = "20250520000000Z",
        .this_update = "20250501000000Z",
        .next_update = "20250701000000Z",
    }};
    const revoked_ocsp_der = try x509.buildBasicOcspResponse(gpa, root_key, root, .{
        .produced_at = "20250501000000Z",
        .responses = &revoked_ocsp_item,
    });
    defer gpa.free(revoked_ocsp_der);
    var revoked_ocsp = try x509.parseOcspResponse(gpa, revoked_ocsp_der);
    defer revoked_ocsp.deinit(gpa);
    const revoked_status = try revoked_ocsp.verifyForCertificate(leaf, root, now);
    try ctx.stdout.print(
        "ocsp   : good={s}, revoked={s}, revocationTime={d}\n",
        .{
            ocspStatusText(good_status.status),
            ocspStatusText(revoked_status.status),
            revoked_status.revocation_time.?,
        },
    );

    // --- A DTLS Certificate message carries the whole chain --------------
    const parts = [_][]const u8{ leaf_der, root_der };
    const message = try dtls.buildCertificateMessage(gpa, &parts);
    defer gpa.free(message);
    const parsed = try dtls.parseCertificateMessage(gpa, message);
    defer dtls.deinitCertificateMessage(gpa, parsed);
    try ctx.stdout.print(
        "message: Certificate body {d} B, {d} certificates, round trip: {s}\n",
        .{ message.len, parsed.len, yesNo(std.mem.eql(u8, parsed[0], leaf_der)) },
    );

    // --- Positive path ----------------------------------------------------
    try printResult(ctx, "leaf -> root, trusted root", validateChain(&[_]x509.Certificate{leaf}, root));

    // Verify with the full chain as well: the top of the chain is the root.
    var chain = [_]x509.Certificate{ leaf, root };
    try printResult(ctx, "leaf + root chain", validateChain(chain[0..], root));

    // --- Failure modes ----------------------------------------------------
    const expired_der = try x509.buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "expired leaf",
        .serial = &[_]u8{0x03},
        .not_before = "240101000000Z",
        .not_after = "240201000000Z",
    });
    defer gpa.free(expired_der);
    const expired = try x509.parse(expired_der);
    try printResult(ctx, "expired leaf", validateChain(&[_]x509.Certificate{expired}, root));

    const misnamed_der = try x509.buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "rtc-zig other root",
        .subject_common_name = "misnamed leaf",
        .serial = &[_]u8{0x04},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(misnamed_der);
    const misnamed = try x509.parse(misnamed_der);
    var misnamed_chain = [_]x509.Certificate{ misnamed, root };
    try printResult(ctx, "issuer CN does not match", validateChain(misnamed_chain[0..], root));

    // A certificate without basicConstraints cannot issue one.
    const impostor_der = try x509.buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "impostor",
        .subject_common_name = "impostor",
        .serial = &[_]u8{0x05},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(impostor_der);
    const impostor_leaf_der = try x509.buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "impostor",
        .subject_common_name = "impostor leaf",
        .serial = &[_]u8{0x06},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(impostor_leaf_der);
    var impostor_chain = [_]x509.Certificate{
        try x509.parse(impostor_leaf_der),
        try x509.parse(impostor_der),
    };
    try printResult(ctx, "issuer without CA bit", validateChain(impostor_chain[0..], root));

    const unrelated_key = x509.EcdsaKeyPair.generate(ctx.io);
    const unrelated_der = try x509.buildSignedP256(gpa, unrelated_key, unrelated_key, .{
        .issuer_common_name = "unrelated root",
        .subject_common_name = "unrelated root",
        .serial = &[_]u8{0x07},
        .not_before = "250101000000Z",
        .not_after = "350101000000Z",
        .is_ca = true,
    });
    defer gpa.free(unrelated_der);
    const unrelated = try x509.parse(unrelated_der);
    try printResult(ctx, "root not in trust store", validateChain(&[_]x509.Certificate{leaf}, unrelated));

    const tampered = try gpa.dupe(u8, leaf_der);
    defer gpa.free(tampered);
    tampered[leaf_der.len - 1] ^= 0x01;
    const bad_leaf = try x509.parse(tampered);
    var bad_chain = [_]x509.Certificate{ bad_leaf, root };
    try printResult(ctx, "corrupted leaf signature", validateChain(bad_chain[0..], root));

    // --- Extensions: keyUsage and pathLen --------------------------------
    const ca_key = x509.EcdsaKeyPair.generate(ctx.io);
    const strict_ca_der = try x509.buildSignedP256(gpa, ca_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "strict ca",
        .serial = &[_]u8{0x08},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .is_ca = true,
        .path_len = 0,
        .key_usage = x509.KeyUsage.key_cert_sign,
    });
    defer gpa.free(strict_ca_der);
    const strict_ca = try x509.parse(strict_ca_der);

    // One intermediate CA below a pathLen 0 CA is still allowed.
    const ok_leaf_der = try x509.buildSignedP256(gpa, leaf_key, ca_key, .{
        .issuer_common_name = "strict ca",
        .subject_common_name = "strict leaf",
        .serial = &[_]u8{0x09},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(ok_leaf_der);
    var ok_chain = [_]x509.Certificate{ try x509.parse(ok_leaf_der), strict_ca, root };
    try printResult(ctx, "pathLen 0, no CA below", validateChain(ok_chain[0..], root));

    const deeper_ca_der = try x509.buildSignedP256(gpa, ca_key, ca_key, .{
        .issuer_common_name = "strict ca",
        .subject_common_name = "deeper ca",
        .serial = &[_]u8{0x0a},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .is_ca = true,
    });
    defer gpa.free(deeper_ca_der);
    const deeper_leaf_der = try x509.buildSignedP256(gpa, leaf_key, ca_key, .{
        .issuer_common_name = "deeper ca",
        .subject_common_name = "deeper leaf",
        .serial = &[_]u8{0x0b},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(deeper_leaf_der);
    var deep_chain = [_]x509.Certificate{
        try x509.parse(deeper_leaf_der),
        try x509.parse(deeper_ca_der),
        strict_ca,
        root,
    };
    try printResult(ctx, "pathLen 0 with a CA below", validateChain(deep_chain[0..], root));

    const no_cert_sign_der = try x509.buildSignedP256(gpa, ca_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "crl-only ca",
        .serial = &[_]u8{0x0c},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .is_ca = true,
        .key_usage = x509.KeyUsage.crl_sign,
    });
    defer gpa.free(no_cert_sign_der);
    const no_cert_sign_leaf_der = try x509.buildSignedP256(gpa, leaf_key, ca_key, .{
        .issuer_common_name = "crl-only ca",
        .subject_common_name = "crl-only leaf",
        .serial = &[_]u8{0x0d},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(no_cert_sign_leaf_der);
    var no_cert_sign_chain = [_]x509.Certificate{
        try x509.parse(no_cert_sign_leaf_der),
        try x509.parse(no_cert_sign_der),
    };
    try printResult(ctx, "CA without keyCertSign", validateChain(no_cert_sign_chain[0..], root));

    // --- Name constraints: DNS, URI and IP subtrees -----------------------
    const policy = x509.NameConstraintsInput{
        .permitted = &.{
            .{ .dns = "example.com" },
            .{ .uri = ".example.com" },
            .{ .ipv4 = .{
                .network = .{ 192, 0, 2, 0 },
                .mask = .{ 255, 255, 255, 0 },
            } },
            .{ .ipv6 = .{
                .network = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
                .mask = .{ 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            } },
        },
        .excluded = &.{
            .{ .dns = "bad.example.com" },
        },
    };
    const policy_ca_key = x509.EcdsaKeyPair.generate(ctx.io);
    const policy_ca_der = try x509.buildSignedP256(gpa, policy_ca_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "constrained ca",
        .serial = &[_]u8{0x20},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .is_ca = true,
        .path_len = 0,
        .key_usage = x509.KeyUsage.key_cert_sign,
        .name_constraints = policy,
    });
    defer gpa.free(policy_ca_der);
    const policy_ca = try x509.parse(policy_ca_der);

    const permitted_names = [_]x509.SubjectAltName{
        .{ .dns = "www.example.com" },
        .{ .uri = "https://api.example.com/v1" },
        .{ .ipv4 = .{ 192, 0, 2, 9 } },
        .{ .ipv6 = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9 } },
    };
    const permitted_leaf_der = try x509.buildSignedP256(gpa, leaf_key, policy_ca_key, .{
        .issuer_common_name = "constrained ca",
        .subject_common_name = "permitted leaf",
        .serial = &[_]u8{0x21},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .subject_alt_names = &permitted_names,
    });
    defer gpa.free(permitted_leaf_der);
    const permitted_leaf = try x509.parse(permitted_leaf_der);
    try printResult(ctx, "name constraints: permitted names", validateChain(
        &[_]x509.Certificate{ permitted_leaf, policy_ca, root },
        root,
    ));

    const outside_names = [_]x509.SubjectAltName{.{ .dns = "www.other.test" }};
    const outside_leaf_der = try x509.buildSignedP256(gpa, leaf_key, policy_ca_key, .{
        .issuer_common_name = "constrained ca",
        .subject_common_name = "outside leaf",
        .serial = &[_]u8{0x22},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .subject_alt_names = &outside_names,
    });
    defer gpa.free(outside_leaf_der);
    const outside_leaf = try x509.parse(outside_leaf_der);
    try printResult(ctx, "name constraints: DNS outside subtree", validateChain(
        &[_]x509.Certificate{ outside_leaf, policy_ca, root },
        root,
    ));

    // --- Revocation via CRL ----------------------------------------------
    const revoked_entries = [_]x509.CrlEntry{
        .{ .serial = &[_]u8{0x02}, .revocation_time = "250501000000Z" },
    };
    const crl_der = try x509.buildCrl(
        gpa,
        root_key,
        "rtc-zig root",
        "250501000000Z",
        "250701000000Z",
        &revoked_entries,
    );
    defer gpa.free(crl_der);
    var crl = try x509.parseCrl(gpa, crl_der);
    defer crl.deinit(gpa);
    try ctx.stdout.print(
        "crl    : issuer \"{s}\", {d} revoked serial(s), covers now: {s}\n",
        .{ crl.issuer_common_name, crl.revoked.len, yesNo(crl.covers(now)) },
    );
    try printCrlResult(ctx, "leaf serial on the CRL", x509.validateChainWithCrl(
        &[_]x509.Certificate{leaf},
        &[_]x509.Certificate{root},
        now,
        crl,
    ));
    const unlisted_der = try x509.buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "rtc-zig root",
        .subject_common_name = "unlisted leaf",
        .serial = &[_]u8{0x0e},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(unlisted_der);
    try printCrlResult(ctx, "unlisted leaf", x509.validateChainWithCrl(
        &[_]x509.Certificate{try x509.parse(unlisted_der)},
        &[_]x509.Certificate{root},
        now,
        crl,
    ));

    const stale_crl_der = try x509.buildCrl(
        gpa,
        root_key,
        "rtc-zig root",
        "250401000000Z",
        "250501000000Z",
        &revoked_entries,
    );
    defer gpa.free(stale_crl_der);
    var stale_crl = try x509.parseCrl(gpa, stale_crl_der);
    defer stale_crl.deinit(gpa);
    try printCrlResult(ctx, "expired CRL", x509.validateChainWithCrl(
        &[_]x509.Certificate{leaf},
        &[_]x509.Certificate{root},
        now,
        stale_crl,
    ));

    if (args.value(argv, "--out")) |prefix| {
        try writeDer(ctx, prefix, "root", root_der);
        try writeDer(ctx, prefix, "leaf", leaf_der);
        try writeDer(ctx, prefix, "constrained-ca", policy_ca_der);
        try writeDer(ctx, prefix, "permitted-leaf", permitted_leaf_der);
        try writeDer(ctx, prefix, "outside-leaf", outside_leaf_der);
        try writeDer(ctx, prefix, "ocsp-good", good_ocsp_der);
        try writeDer(ctx, prefix, "ocsp-revoked", revoked_ocsp_der);
        try writeDer(ctx, prefix, "revoked", crl_der);
    }
}

fn validateChain(chain: []const x509.Certificate, root: x509.Certificate) x509.ChainError!void {
    const roots = [_]x509.Certificate{root};
    return x509.validateChain(chain, roots[0..], try x509.parseTime(0x17, now_text));
}

fn printResult(ctx: Context, label: []const u8, result: x509.ChainError!void) !void {
    if (result) |_| {
        try ctx.stdout.print("check  : {s} -> accepted\n", .{label});
    } else |err| {
        try ctx.stdout.print("check  : {s} -> {s}\n", .{ label, @errorName(err) });
    }
}

fn printCrlResult(ctx: Context, label: []const u8, result: x509.ChainError!void) !void {
    if (result) |_| {
        try ctx.stdout.print("revoke : {s} -> accepted\n", .{label});
    } else |err| {
        try ctx.stdout.print("revoke : {s} -> {s}\n", .{ label, @errorName(err) });
    }
}

fn showCertificate(
    ctx: Context,
    label: []const u8,
    length: usize,
    certificate: x509.Certificate,
) !void {
    try ctx.stdout.print(
        "{s}: {d} B, subject \"{s}\", issuer \"{s}\", CA {s}\n",
        .{
            label,
            length,
            certificate.common_name,
            certificate.issuer_common_name,
            yesNo(certificate.is_ca),
        },
    );
    try ctx.stdout.print(
        "        validity {d}..{d}, keyUsage {s}\n",
        .{
            certificate.validity.not_before,
            certificate.validity.not_after,
            usageText(certificate.key_usage),
        },
    );
    if (certificate.path_len) |limit| {
        try ctx.stdout.print("        pathLen {d}\n", .{limit});
    }
}

fn usageText(usage: ?u16) []const u8 {
    const bits = usage orelse return "-";
    if (bits == (x509.KeyUsage.key_cert_sign | x509.KeyUsage.crl_sign)) return "keyCertSign,cRLSign";
    if (bits == x509.KeyUsage.key_cert_sign) return "keyCertSign";
    if (bits == x509.KeyUsage.digital_signature) return "digitalSignature";
    if (bits == x509.KeyUsage.key_encipherment) return "keyEncipherment";
    if (bits == x509.KeyUsage.crl_sign) return "cRLSign";
    return "other";
}

fn writeDer(ctx: Context, prefix: []const u8, suffix: []const u8, der: []const u8) !void {
    const path = try std.fmt.allocPrint(ctx.gpa, "{s}-{s}.der", .{ prefix, suffix });
    defer ctx.gpa.free(path);

    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = der }) catch |err| {
        try ctx.stdout.print("cannot write '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };
    try ctx.stdout.print("wrote  : {s} ({d} bytes, DER)\n", .{ path, der.len });
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn ocspStatusText(status: x509.OcspCertStatus) []const u8 {
    return switch (status) {
        .good => "good",
        .revoked => "revoked",
        .unknown => "unknown",
    };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Build a CA root and a leaf certificate, then validate the chain.
        \\
        \\Usage:
        \\  rtc-zig run ch07/19_dtls_chain [options]
        \\
        \\Options:
        \\  --out <prefix>   Write root, leaf, constrained CA and CRL DER files
        \\
    );
}

test "lesson chain validates the leaf against the root" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root_key = x509.EcdsaKeyPair.generate(io);
    const leaf_key = x509.EcdsaKeyPair.generate(io);

    const root_der = try x509.buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "root",
        .serial = &[_]u8{0x31},
        .not_before = "250101000000Z",
        .not_after = "350101000000Z",
        .is_ca = true,
    });
    defer gpa.free(root_der);
    const leaf_der = try x509.buildSignedP256(gpa, leaf_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "leaf",
        .serial = &[_]u8{0x32},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
    });
    defer gpa.free(leaf_der);

    const root = try x509.parse(root_der);
    const leaf = try x509.parse(leaf_der);
    try validateChain(&[_]x509.Certificate{leaf}, root);
    var self_signed_chain = [_]x509.Certificate{ leaf, leaf };
    try std.testing.expectError(
        error.NotACertificateAuthority,
        validateChain(self_signed_chain[0..], root),
    );
}
