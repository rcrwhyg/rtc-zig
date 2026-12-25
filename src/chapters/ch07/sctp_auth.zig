//! SCTP AUTH chunk (RFC 4895): signing, verification and key rotation.
//!
//! AUTH signs the *whole* SCTP packet. Both the packet checksum and the AUTH
//! HMAC field are set to zero for the computation, so an attacker cannot hide
//! a modified payload by recomputing the CRC: the HMAC still changes.
//!
//!   1. one DATA chunk plus an AUTH chunk (key id 1, HMAC-SHA1), verified ok;
//!   2. flip one payload byte and repair the CRC -> bad_hmac;
//!   3. remove the key -> unknown_key; strip the chunk -> missing;
//!   4. HMAC-SHA256 variant (32-byte MAC);
//!   5. rotate to key id 2: the old packet no longer verifies.
//!
//! The two MACs are cross-checked by `tools/sctp_auth_vectors.py`.
//!
//!   rtc-zig run ch07/28_sctp_auth

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const sctp = @import("../../rtc/sctp.zig");

const key_id_sha1: u16 = 1;
const key_id_sha256: u16 = 2;
const first_key = "sctp-shared-key";
const second_key = "rotated-shared-key";
/// DATA chunk header: type/flags/length (4) + TSN/stream/SSN/PPID (12).
const data_chunk_header = 16;

pub fn run(ctx: Context) !void {
    if (args.flag(ctx.args, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    var keyring = sctp.Keyring.init(gpa);
    defer keyring.deinit();
    try keyring.put(.{ .id = key_id_sha1, .bytes = first_key });
    try keyring.put(.{ .id = key_id_sha256, .bytes = second_key });

    const data_chunk = try sctp.buildDataChunk(
        gpa,
        sctp.data_flags.beginning | sctp.data_flags.ending,
        1000,
        0,
        0,
        sctp.ppid.webrtc_string,
        "hello auth",
    );
    defer gpa.free(data_chunk);
    const chunks = [_][]const u8{data_chunk};

    const packet = try sctp.buildAuthenticatedPacket(gpa, 5000, 5000, 0xAABB_CCDD, &chunks, .{
        .key_id = key_id_sha1,
        .key = first_key,
    });
    defer gpa.free(packet);

    try ctx.stdout.print(
        "packet  : {d} B, DATA + AUTH (key {d}, HMAC-SHA1), MAC ",
        .{ packet.len, key_id_sha1 },
    );
    try writeHex(ctx, packet[48..68]);
    try ctx.stdout.writeByte('\n');

    try ctx.stdout.print("verify  : {s}\n", .{@tagName(sctp.verifyAuth(gpa, packet, &keyring))});

    // --- Tamper with the payload and repair the CRC ----------------------
    const tampered = try gpa.dupe(u8, packet);
    defer gpa.free(tampered);
    tampered[sctp.header_length + data_chunk_header] ^= 0x01;
    std.mem.writeInt(u32, tampered[8..12], 0, .big);
    std.mem.writeInt(u32, tampered[8..12], sctp.packetChecksum(tampered), .big);
    try ctx.stdout.print("tamper  : payload byte flipped + CRC repaired -> {s}\n", .{
        @tagName(sctp.verifyAuth(gpa, tampered, &keyring)),
    });

    // --- Missing key and missing chunk -----------------------------------
    var without_key = sctp.Keyring.init(gpa);
    defer without_key.deinit();
    try without_key.put(.{ .id = key_id_sha256, .bytes = second_key });
    try ctx.stdout.print("no key  : key id {d} removed -> {s}\n", .{
        key_id_sha1,
        @tagName(sctp.verifyAuth(gpa, packet, &without_key)),
    });

    const plain = try sctp.buildPacket(gpa, 5000, 5000, 0xAABB_CCDD, &chunks);
    defer gpa.free(plain);
    try ctx.stdout.print("no auth : AUTH chunk stripped -> {s}\n", .{
        @tagName(sctp.verifyAuth(gpa, plain, &keyring)),
    });

    // --- HMAC-SHA256 -----------------------------------------------------
    const sha256_packet = try sctp.buildAuthenticatedPacket(gpa, 5000, 5000, 0xAABB_CCDD, &chunks, .{
        .key_id = key_id_sha256,
        .algorithm = sctp.auth.hmac.sha256,
        .key = second_key,
    });
    defer gpa.free(sha256_packet);
    try ctx.stdout.print("sha256  : {d} B, MAC ", .{sha256_packet.len});
    try writeHex(ctx, sha256_packet[48..80]);
    try ctx.stdout.print(", verify {s}\n", .{
        @tagName(sctp.verifyAuth(gpa, sha256_packet, &keyring)),
    });

    // --- Key rotation ----------------------------------------------------
    try ctx.stdout.print("rotate  : drop key {d}", .{key_id_sha1});
    _ = keyring.remove(key_id_sha1);
    try ctx.stdout.print(", old packet -> {s}", .{
        @tagName(sctp.verifyAuth(gpa, packet, &keyring)),
    });

    const rotated = try sctp.buildAuthenticatedPacket(gpa, 5000, 5000, 0xAABB_CCDD, &chunks, .{
        .key_id = key_id_sha256,
        .algorithm = sctp.auth.hmac.sha256,
        .key = second_key,
    });
    defer gpa.free(rotated);
    try ctx.stdout.print(", new packet -> {s}\n", .{
        @tagName(sctp.verifyAuth(gpa, rotated, &keyring)),
    });

    try ctx.stdout.writeAll(
        "          (SHA-1 MAC cross-checked by tools/sctp_auth_vectors.py)\n",
    );
}

fn writeHex(ctx: Context, bytes: []const u8) !void {
    for (bytes) |byte| try ctx.stdout.print("{x:0>2}", .{byte});
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Sign and verify SCTP packets with RFC 4895 AUTH, show tamper
        \\detection and key rotation.
        \\
        \\Usage:
        \\  rtc-zig run ch07/28_sctp_auth
        \\
    );
}
