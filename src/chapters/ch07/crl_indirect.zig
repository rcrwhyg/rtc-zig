//! Indirect and delta CRLs.
//!
//! Provenance: external-spec (RFC 5280 sections 5.2.3, 5.2.4, 5.2.5 and
//! 5.3.3) + project-original lesson.
//!
//! A root CA issues an indirect CRL for a leaf signed by an intermediate CA,
//! then publishes a delta that removes the old entry (`removeFromCRL`) and
//! revokes a second leaf. The course validates the base and merged results at
//! a fixed time and can write the DER artifacts for OpenSSL inspection.
//!
//!   rtc-zig run ch07/31_crl_indirect
//!   rtc-zig run ch07/31_crl_indirect -- --out /tmp/crl

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const x509 = @import("../../rtc/x509.zig");

const now_text = "250601000000Z";

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;
    const now = try x509.parseTime(0x17, now_text);
    const root_key = x509.EcdsaKeyPair.generate(ctx.io);
    const intermediate_key = x509.EcdsaKeyPair.generate(ctx.io);
    const leaf_key = x509.EcdsaKeyPair.generate(ctx.io);

    const root_der = try x509.buildSignedP256(gpa, root_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "root",
        .serial = &[_]u8{0x01},
        .not_before = "200101000000Z",
        .not_after = "400101000000Z",
        .is_ca = true,
        .path_len = 1,
        .key_usage = x509.KeyUsage.key_cert_sign | x509.KeyUsage.crl_sign,
    });
    defer gpa.free(root_der);
    const root = try x509.parse(root_der);

    const intermediate_der = try x509.buildSignedP256(gpa, intermediate_key, root_key, .{
        .issuer_common_name = "root",
        .subject_common_name = "intermediate",
        .serial = &[_]u8{0x02},
        .not_before = "250101000000Z",
        .not_after = "300101000000Z",
        .is_ca = true,
        .path_len = 0,
        .key_usage = x509.KeyUsage.key_cert_sign,
    });
    defer gpa.free(intermediate_der);
    const intermediate = try x509.parse(intermediate_der);

    const leaf_a_der = try x509.buildSignedP256(gpa, leaf_key, intermediate_key, .{
        .issuer_common_name = "intermediate",
        .subject_common_name = "leaf a",
        .serial = &[_]u8{0x03},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .key_usage = x509.KeyUsage.digital_signature,
    });
    defer gpa.free(leaf_a_der);
    const leaf_a = try x509.parse(leaf_a_der);

    const leaf_b_der = try x509.buildSignedP256(gpa, leaf_key, intermediate_key, .{
        .issuer_common_name = "intermediate",
        .subject_common_name = "leaf b",
        .serial = &[_]u8{0x04},
        .not_before = "250401000000Z",
        .not_after = "250801000000Z",
        .key_usage = x509.KeyUsage.digital_signature,
    });
    defer gpa.free(leaf_b_der);
    const leaf_b = try x509.parse(leaf_b_der);

    const chain_a = [_]x509.Certificate{ leaf_a, intermediate, root };
    const chain_b = [_]x509.Certificate{ leaf_b, intermediate, root };
    const roots = [_]x509.Certificate{root};

    const base_entries = [_]x509.CrlEntry{.{
        .serial = leaf_a.serial,
        .revocation_time = "250520000000Z",
        .certificate_issuer_common_name = "intermediate",
        .reason = 1,
    }};
    const base_der = try x509.buildCrlWithOptions(gpa, root_key, .{
        .issuer_common_name = "root",
        .this_update = "250501000000Z",
        .next_update = "250701000000Z",
        .entries = &base_entries,
        .crl_number = &[_]u8{0x01},
        .indirect_crl = true,
    });
    defer gpa.free(base_der);
    var base_crl = try x509.parseCrl(gpa, base_der);
    defer base_crl.deinit(gpa);

    const delta_entries = [_]x509.CrlEntry{
        .{
            .serial = leaf_a.serial,
            .revocation_time = "250525000000Z",
            .certificate_issuer_common_name = "intermediate",
            .reason = 8, // removeFromCRL
        },
        .{
            .serial = leaf_b.serial,
            .revocation_time = "250526000000Z",
            .certificate_issuer_common_name = "intermediate",
            .reason = 1,
        },
    };
    const delta_der = try x509.buildCrlWithOptions(gpa, root_key, .{
        .issuer_common_name = "root",
        .this_update = "250527000000Z",
        .next_update = "250701000000Z",
        .entries = &delta_entries,
        .crl_number = &[_]u8{0x02},
        .base_crl_number = &[_]u8{0x01},
        .indirect_crl = true,
    });
    defer gpa.free(delta_der);
    var delta_crl = try x509.parseCrl(gpa, delta_der);
    defer delta_crl.deinit(gpa);

    try ctx.stdout.print(
        "base   : indirect={s}, crlNumber=1, entries={d}\n",
        .{ yesNo(base_crl.indirect_crl), base_crl.revoked.len },
    );
    try ctx.stdout.print(
        "delta  : baseCRLNumber=1, crlNumber=2, entries={d}\n",
        .{delta_crl.revoked.len},
    );
    try printResult(ctx, "base CRL: leaf A", x509.validateChainWithCrl(
        &chain_a,
        &roots,
        now,
        base_crl,
    ));
    try printResult(ctx, "base + delta: leaf A (removed)", x509.validateChainWithCrlAndDelta(
        &chain_a,
        &roots,
        now,
        base_crl,
        delta_crl,
    ));
    try printResult(ctx, "base + delta: leaf B (revoked)", x509.validateChainWithCrlAndDelta(
        &chain_b,
        &roots,
        now,
        base_crl,
        delta_crl,
    ));

    if (args.value(argv, "--out")) |prefix| {
        try writeDer(ctx, prefix, "root", root_der);
        try writeDer(ctx, prefix, "intermediate", intermediate_der);
        try writeDer(ctx, prefix, "leaf-a", leaf_a_der);
        try writeDer(ctx, prefix, "leaf-b", leaf_b_der);
        try writeDer(ctx, prefix, "base-indirect", base_der);
        try writeDer(ctx, prefix, "delta-indirect", delta_der);
    }
}

fn printResult(ctx: Context, label: []const u8, result: x509.ChainError!void) !void {
    if (result) |_| {
        try ctx.stdout.print("check  : {s} -> accepted\n", .{label});
    } else |err| {
        try ctx.stdout.print("check  : {s} -> {s}\n", .{ label, @errorName(err) });
    }
}

fn writeDer(ctx: Context, prefix: []const u8, suffix: []const u8, der: []const u8) !void {
    const path = try ctx.gpa.print("{s}-{s}.der", .{ prefix, suffix });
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

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Build and validate an indirect base CRL plus a delta CRL.
        \\
        \\Usage:
        \\  rtc-zig run ch07/31_crl_indirect [options]
        \\
        \\Options:
        \\  --out <prefix>   Write certificates and both CRLs as DER
        \\
    );
}
