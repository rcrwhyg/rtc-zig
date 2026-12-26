//! DTLS 1.2 handshake skeleton (TOC ch07 / 7.3.4, project module).
//!
//! Runs a cookie round trip and the first flight locally: ClientHello,
//! HelloVerifyRequest, a second ClientHello with the cookie, and ServerHello.
//! Then both sides derive the same X25519 pre-master secret, master secret and
//! AES-128-GCM key block, and the client's Finished message is protected and
//! verified as an epoch-1 record.
//!
//! Certificates, ServerKeyExchange signatures and retransmission are out of
//! scope; see `src/rtc/dtls.zig`. No network is used.
//!
//!   rtc-zig run ch07/06_dtls

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const dtls = @import("../../rtc/dtls.zig");
const hex = @import("../../common/hex.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    // --- Key pairs and client extensions ---------------------------------
    const client_keys = dtls.ecdhe.generate(ctx.io);
    const server_keys = dtls.ecdhe.generate(ctx.io);

    var client_random: [32]u8 = undefined;
    ctx.io.random(&client_random);
    var server_random: [32]u8 = undefined;
    ctx.io.random(&server_random);

    const groups = [_]u16{dtls.named_group.x25519};
    const groups_data = try dtls.supportedGroupsData(gpa, &groups);
    defer gpa.free(groups_data);
    const formats_data = try dtls.ecPointFormatsData(gpa, &[_]u8{0});
    defer gpa.free(formats_data);
    const srtp_profiles = [_]u16{ 0x0001, 0x0007 };
    const srtp_data = try dtls.useSrtpData(gpa, &srtp_profiles, &.{});
    defer gpa.free(srtp_data);

    const offer_inputs = [_]dtls.ExtensionInput{
        .{ .kind = dtls.extension_type.supported_groups, .data = groups_data },
        .{ .kind = dtls.extension_type.ec_point_formats, .data = formats_data },
        .{ .kind = dtls.extension_type.use_srtp, .data = srtp_data },
    };
    const offer_block = try dtls.buildExtensionBlock(gpa, &offer_inputs);
    defer gpa.free(offer_block);

    const suites = [_]u16{
        dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256,
        dtls.cipher_suite.ecdhe_rsa_aes_128_gcm_sha256,
        dtls.cipher_suite.ecdhe_ecdsa_chacha20_poly1305_sha256,
    };

    try ctx.stdout.print("client public : ", .{});
    try writeHexLine(ctx.stdout, &client_keys.public_key);
    try ctx.stdout.print("server public : ", .{});
    try writeHexLine(ctx.stdout, &server_keys.public_key);

    // --- ClientHello #0 ---------------------------------------------------
    const ch0_body = try dtls.buildClientHello(gpa, .{
        .random = client_random,
        .cipher_suites = &suites,
        .extensions = offer_block[2..],
    });
    defer gpa.free(ch0_body);
    const ch0 = try dtls.buildHandshake(gpa, dtls.handshake_type.client_hello, 0, ch0_body);
    defer gpa.free(ch0);
    const ch0_record = try dtls.buildRecord(gpa, dtls.content_type.handshake, 0, 0, dtls.protocol_version.dtls1_2, ch0);
    defer gpa.free(ch0_record);

    const ch0_message = try dtls.parseHandshake(ch0);
    var hello0 = try dtls.parseClientHello(gpa, ch0_message.body);
    defer hello0.deinit(gpa);

    try ctx.stdout.print(
        "\nClientHello #0: record {d} B, handshake {d} B, cookie {d} B\n",
        .{ ch0_record.len, ch0.len, hello0.cookie.len },
    );

    // --- HelloVerifyRequest ----------------------------------------------
    var cookie: [16]u8 = undefined;
    ctx.io.random(&cookie);

    const hvr_body = try dtls.buildHelloVerifyRequest(gpa, dtls.protocol_version.dtls1_2, &cookie);
    defer gpa.free(hvr_body);
    const hvr = try dtls.buildHandshake(gpa, dtls.handshake_type.hello_verify_request, 0, hvr_body);
    defer gpa.free(hvr);
    const hvr_record = try dtls.buildRecord(gpa, dtls.content_type.handshake, 0, 0, dtls.protocol_version.dtls1_2, hvr);
    defer gpa.free(hvr_record);

    try ctx.stdout.print("HelloVerifyRequest: record {d} B, cookie {d} B: ", .{ hvr_record.len, cookie.len });
    try writeHexLine(ctx.stdout, &cookie);

    // --- ClientHello #1 ---------------------------------------------------
    const ch1_body = try dtls.buildClientHello(gpa, .{
        .random = client_random,
        .cookie = &cookie,
        .cipher_suites = &suites,
        .extensions = offer_block[2..],
    });
    defer gpa.free(ch1_body);
    const ch1 = try dtls.buildHandshake(gpa, dtls.handshake_type.client_hello, 1, ch1_body);
    defer gpa.free(ch1);
    const ch1_record = try dtls.buildRecord(gpa, dtls.content_type.handshake, 0, 1, dtls.protocol_version.dtls1_2, ch1);
    defer gpa.free(ch1_record);

    const ch1_message = try dtls.parseHandshake(ch1);
    var hello1 = try dtls.parseClientHello(gpa, ch1_message.body);
    defer hello1.deinit(gpa);
    const offered = try dtls.parseExtensions(gpa, hello1.extensions);
    defer gpa.free(offered);
    const offered_srtp = dtls.findExtension(offered, dtls.extension_type.use_srtp);

    try ctx.stdout.print(
        "ClientHello #1: record {d} B, cookie echoed {s}, suites {d}, srtp {s}\n",
        .{
            ch1_record.len,
            if (std.mem.eql(u8, hello1.cookie, &cookie)) "yes" else "no",
            hello1.cipher_suites.len,
            if (offered_srtp != null) "offered" else "absent",
        },
    );

    // --- ServerHello ------------------------------------------------------
    const answer_inputs = [_]dtls.ExtensionInput{
        .{ .kind = dtls.extension_type.ec_point_formats, .data = formats_data },
        .{ .kind = dtls.extension_type.use_srtp, .data = srtp_data },
    };
    const answer_block = try dtls.buildExtensionBlock(gpa, &answer_inputs);
    defer gpa.free(answer_block);

    const sh_body = try dtls.buildServerHello(gpa, .{
        .random = server_random,
        .cipher_suite = dtls.cipher_suite.ecdhe_ecdsa_aes_128_gcm_sha256,
        .extensions = answer_block[2..],
    });
    defer gpa.free(sh_body);
    const sh = try dtls.buildHandshake(gpa, dtls.handshake_type.server_hello, 1, sh_body);
    defer gpa.free(sh);
    const sh_record = try dtls.buildRecord(gpa, dtls.content_type.handshake, 0, 1, dtls.protocol_version.dtls1_2, sh);
    defer gpa.free(sh_record);

    const sh_message = try dtls.parseHandshake(sh);
    var hello_server = try dtls.parseServerHello(gpa, sh_message.body);
    defer hello_server.deinit(gpa);

    try ctx.stdout.print(
        "ServerHello:     record {d} B, handshake {d} B, suite 0x{x:0>4}\n",
        .{ sh_record.len, sh.len, hello_server.cipher_suite },
    );

    // --- Key schedule -----------------------------------------------------
    const pre_master_client = try dtls.ecdhe.preMasterSecret(client_keys.secret_key, server_keys.public_key);
    const pre_master_server = try dtls.ecdhe.preMasterSecret(server_keys.secret_key, client_keys.public_key);
    const master = dtls.masterSecret(&pre_master_client, &client_random, &server_random);
    const block = dtls.keyBlock(&master, &client_random, &server_random);

    try ctx.stdout.writeAll("\npre-master    : ");
    try writeHexLine(ctx.stdout, &pre_master_client);
    try ctx.stdout.print("server matches: {s}\n", .{
        if (std.mem.eql(u8, &pre_master_client, &pre_master_server)) "yes" else "no",
    });
    try ctx.stdout.writeAll("master secret : ");
    try writeHexLine(ctx.stdout, &master);
    try ctx.stdout.writeAll("client key    : ");
    try writeHexLine(ctx.stdout, &block.client_write_key);
    try ctx.stdout.writeAll("server key    : ");
    try writeHexLine(ctx.stdout, &block.server_write_key);

    // --- Finished ---------------------------------------------------------
    var transcript = dtls.Transcript.init();
    transcript.add(ch1);
    transcript.add(sh);
    const transcript_hash = transcript.digest();

    const verify_data = dtls.finishedVerifyData(&master, "client finished", &transcript_hash);
    try ctx.stdout.writeAll("verify_data   : ");
    try writeHexLine(ctx.stdout, &verify_data);

    const finished = try dtls.buildHandshake(gpa, dtls.handshake_type.finished, 2, &verify_data);
    defer gpa.free(finished);

    const client_aead = dtls.Keys{
        .key = block.client_write_key,
        .iv = block.client_write_iv,
    };
    const finished_record = try dtls.encryptRecord(
        gpa,
        client_aead,
        1,
        0,
        dtls.content_type.handshake,
        dtls.protocol_version.dtls1_2,
        finished,
    );
    defer gpa.free(finished_record);

    const records = try dtls.parseRecords(gpa, finished_record);
    defer gpa.free(records);
    const plaintext = try dtls.decryptRecord(gpa, client_aead, records[0]);
    defer gpa.free(plaintext);

    const finished_message = try dtls.parseHandshake(plaintext);
    const verified = std.mem.eql(u8, finished_message.body, &verify_data);

    try ctx.stdout.print(
        "\nFinished record: {d} B (handshake {d} + tag {d} + explicit nonce {d})\n",
        .{
            finished_record.len,
            finished.len,
            dtls.aead_tag_length,
            dtls.explicit_nonce_length,
        },
    );
    try ctx.stdout.print("decrypts: {s}, verify_data matches: {s}\n", .{
        if (plaintext.len == finished.len) "yes" else "no",
        if (verified) "yes" else "no",
    });

    // A protected record is authenticated: one flipped byte must fail.
    const tampered = try gpa.dupe(u8, finished_record);
    defer gpa.free(tampered);
    tampered[tampered.len - 1] ^= 0x01;
    const tampered_records = try dtls.parseRecords(gpa, tampered);
    defer gpa.free(tampered_records);

    const outcome = if (dtls.decryptRecord(gpa, client_aead, tampered_records[0])) |buffer| blk: {
        gpa.free(buffer);
        break :blk "accepted";
    } else |err| @errorName(err);
    try ctx.stdout.print("tampered record: {s}\n", .{outcome});

    try ctx.stdout.writeAll("\nFinished record hex:\n");
    try hex.write(ctx.stdout, finished_record, .{ .style = .xxd, .width = 16 });
}

fn writeHexLine(writer: *std.Io.Writer, data: []const u8) !void {
    var buffer: [128]u8 = undefined;
    if (data.len * 2 > buffer.len) return error.NoSpaceLeft;
    const encoded = buffer[0 .. data.len * 2];
    try hex.encodeInto(encoded, data, .lower);
    try writer.writeAll(encoded);
    try writer.writeByte('\n');
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run the DTLS 1.2 cookie exchange, derive the key block and protect
        \\a Finished message. Certificates, ServerKeyExchange signatures and
        \\CertificateVerify are covered by ch07/15..17.
        \\
        \\Usage:
        \\  rtc-zig run ch07/06_dtls
        \\
    );
}
