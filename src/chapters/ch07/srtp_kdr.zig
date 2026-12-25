//! SRTP key derivation rate (`key_derivation_rate`), RFC 3711 section 4.3.
//!
//! With `kdr = 0` the session keys are derived once and last for the whole
//! master key lifetime. With a non-zero rate the derivation input is
//! `r = index DIV kdr`, so the session keys change every `kdr` packets:
//!
//!     key_id = <label> || r      x = key_id XOR master_salt
//!
//! This limits how much ciphertext one session key produces. The IV still uses
//! the full packet index, so a key refresh does not change the keystream
//! position. `KeySchedule` caches the active and previous interval, because a
//! reordered packet can arrive just after a boundary.
//!
//!   rtc-zig run ch07/20_srtp_kdr

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const rtp = @import("../../rtc/rtp.zig");
const rtcp = @import("../../rtc/rtcp.zig");
const srtp = @import("../../rtc/srtp.zig");

const kdr: u32 = 256;
const ssrc: u32 = 0x0bad_cafe;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    var master_key: [srtp.cipher_key_length]u8 = undefined;
    ctx.io.random(&master_key);
    var master_salt: [srtp.salt_length]u8 = undefined;
    ctx.io.random(&master_salt);
    const master = srtp.MasterKeys{ .key = master_key, .salt = master_salt };

    try ctx.stdout.print("master : key {x:0>2}{x:0>2}.. salt {x:0>2}{x:0>2}..\n", .{
        master_key[0],
        master_key[1],
        master_salt[0],
        master_salt[1],
    });
    try ctx.stdout.print(
        "validate: kdr 0={s} 256={s} 100={s} 2^25={s}\n",
        .{
            yesNo(srtp.isValidKdr(0)),
            yesNo(srtp.isValidKdr(256)),
            yesNo(srtp.isValidKdr(100)),
            yesNo(srtp.isValidKdr(1 << 25)),
        },
    );

    // --- kdr = 0: derive once -------------------------------------------
    var fixed = srtp.KeySchedule{ .master = master, .kdr = 0 };
    const first = fixed.keysFor(0);
    const last = fixed.keysFor(1 << 20);
    try ctx.stdout.print(
        "\nkdr 0  : index 0 and 1048576 -> {s} keys, derivations {d}\n",
        .{
            if (std.mem.eql(u8, &first.cipher_key, &last.cipher_key)) "same" else "different",
            fixed.derivations,
        },
    );

    // --- kdr = 256: a new interval every 256 packets ---------------------
    var schedule = srtp.KeySchedule{ .master = master, .kdr = kdr };
    try ctx.stdout.writeAll("\nkdr 256: index    r  cipher key\n");
    for ([_]u48{ 0, 255, 256, 511, 512, 1024 }) |index| {
        const keys = schedule.keysFor(index);
        try ctx.stdout.print("         {d:>6}  {d:>3}  {x:0>2}{x:0>2}{x:0>2}{x:0>2}..\n", .{
            index,
            srtp.rateIndex(kdr, index),
            keys.cipher_key[0],
            keys.cipher_key[1],
            keys.cipher_key[2],
            keys.cipher_key[3],
        });
    }
    try ctx.stdout.print("         derivations so far: {d}\n", .{schedule.derivations});

    // A packet from the previous interval is served from the cache. At this
    // point the active interval is r=4 (index 1024) and the previous one is
    // r=2 (index 512).
    _ = schedule.keysFor(512);
    try ctx.stdout.print("         index 512 is one interval back: derivations {d}\n", .{
        schedule.derivations,
    });

    // --- Round trip across the boundary ---------------------------------
    const packet_255 = try rtp.build(ctx.gpa, .{
        .payload_type = 111,
        .sequence = 255,
        .timestamp = 255 * 960,
        .ssrc = ssrc,
    }, "before the boundary");
    defer ctx.gpa.free(packet_255);
    const packet_256 = try rtp.build(ctx.gpa, .{
        .payload_type = 111,
        .sequence = 256,
        .timestamp = 256 * 960,
        .ssrc = ssrc,
    }, "after the boundary");
    defer ctx.gpa.free(packet_256);

    const protected_255 = try srtp.protect(ctx.gpa, .{
        .keys = schedule.keysFor(255),
        .ssrc = ssrc,
    }, packet_255);
    defer ctx.gpa.free(protected_255);
    const protected_256 = try srtp.protect(ctx.gpa, .{
        .keys = schedule.keysFor(256),
        .ssrc = ssrc,
    }, packet_256);
    defer ctx.gpa.free(protected_256);

    const plain_255 = try srtp.unprotect(ctx.gpa, .{
        .keys = schedule.keysFor(255),
        .ssrc = ssrc,
    }, protected_255);
    defer ctx.gpa.free(plain_255);
    const plain_256 = try srtp.unprotect(ctx.gpa, .{
        .keys = schedule.keysFor(256),
        .ssrc = ssrc,
    }, protected_256);
    defer ctx.gpa.free(plain_256);

    try ctx.stdout.print(
        "\nboundary: seq 255 and 256 round trip: {s}, {s}\n",
        .{
            yesNo(std.mem.eql(u8, packet_255, plain_255)),
            yesNo(std.mem.eql(u8, packet_256, plain_256)),
        },
    );
    try ctx.stdout.print(
        "cross   : old interval on seq 256 -> {s}\n",
        .{crossResult(ctx, .{
            .keys = srtp.deriveSessionKeysForIndex(master, kdr, 0),
            .ssrc = ssrc,
        }, protected_256)},
    );

    // --- SRTCP has its own labels and schedule ---------------------------
    const report = try rtcp.buildReceiverReport(ctx.gpa, .{ .reporter_ssrc = 0x5566_7788 });
    defer ctx.gpa.free(report);

    var srtcp_schedule = srtp.SrtcpKeySchedule{ .master = master, .kdr = kdr };
    const srtcp_255 = try srtp.protectRtcp(ctx.gpa, .{
        .keys = srtcp_schedule.keysFor(255),
    }, 255, report);
    defer ctx.gpa.free(srtcp_255);
    const srtcp_256 = try srtp.protectRtcp(ctx.gpa, .{
        .keys = srtcp_schedule.keysFor(256),
    }, 256, report);
    defer ctx.gpa.free(srtcp_256);

    const srtcp_255_keys = srtcp_schedule.keysFor(255);
    const srtcp_256_keys = srtcp_schedule.keysFor(256);
    var decoded = try srtp.unprotectRtcp(ctx.gpa, .{ .keys = srtcp_256_keys }, srtcp_256);
    defer decoded.deinit(ctx.gpa);

    try ctx.stdout.print(
        "srtcp   : index 255/256 cipher keys {s}, derivations {d}, index {d} decrypted\n",
        .{
            if (std.mem.eql(u8, &srtcp_255_keys.cipher_key, &srtcp_256_keys.cipher_key)) "same" else "differ",
            srtcp_schedule.derivations,
            decoded.index,
        },
    );
    try ctx.stdout.print(
        "srtcp   : old interval on index 256 -> {s}\n",
        .{crossRtcpResult(ctx, .{
            .keys = srtp.deriveSrtcpSessionKeysForIndex(master, kdr, 0),
        }, srtcp_256)},
    );

    // --- AES-GCM derives with the same r ---------------------------------
    var gcm_salt: [srtp.gcm_salt_length]u8 = undefined;
    ctx.io.random(&gcm_salt);
    const gcm_master = srtp.GcmMasterKeys{ .key = master_key, .salt = gcm_salt };
    const gcm_zero = srtp.deriveGcmSessionKeysForIndex(gcm_master, kdr, 0);
    const gcm_one = srtp.deriveGcmSessionKeysForIndex(gcm_master, kdr, 256);
    try ctx.stdout.print(
        "gcm     : r 0 key {x:0>2}{x:0>2}.. vs r 1 key {x:0>2}{x:0>2}.. ({s})\n",
        .{
            gcm_zero.key[0],
            gcm_zero.key[1],
            gcm_one.key[0],
            gcm_one.key[1],
            if (std.mem.eql(u8, &gcm_zero.key, &gcm_one.key)) "same" else "differ",
        },
    );
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn crossResult(ctx: Context, context: srtp.Context, packet: []const u8) []const u8 {
    const plain = srtp.unprotect(ctx.gpa, context, packet) catch |err| return @errorName(err);
    ctx.gpa.free(plain);
    return "accepted (unexpected)";
}

fn crossRtcpResult(ctx: Context, context: srtp.RtcpContext, packet: []const u8) []const u8 {
    var decoded = srtp.unprotectRtcp(ctx.gpa, context, packet) catch |err| return @errorName(err);
    decoded.deinit(ctx.gpa);
    return "accepted (unexpected)";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Show how a non-zero key_derivation_rate rotates SRTP/SRTCP session
        \\keys, and how the schedule caches the active and previous interval.
        \\
        \\Usage:
        \\  rtc-zig run ch07/20_srtp_kdr
        \\
    );
}

test "lesson schedule rotates once per interval" {
    var master_key: [16]u8 = undefined;
    var master_salt: [14]u8 = undefined;
    @memset(master_key[0..], 0x11);
    @memset(master_salt[0..], 0x22);
    const master = srtp.MasterKeys{ .key = master_key, .salt = master_salt };

    var schedule = srtp.KeySchedule{ .master = master, .kdr = kdr };
    const zero = schedule.keysFor(0);
    const last = schedule.keysFor(255);
    try std.testing.expectEqualSlices(u8, &zero.cipher_key, &last.cipher_key);
    _ = schedule.keysFor(256);
    try std.testing.expectEqual(@as(usize, 2), schedule.derivations);
}
