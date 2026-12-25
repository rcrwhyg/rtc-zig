//! RTCP feedback messages (TOC ch07 / 7.4.2 + project WebRTC extensions).
//!
//! Simulates one receiver feedback cycle: pack a loss window into a generic
//! NACK, request a key frame with PLI and FIR, report a bandwidth estimate
//! with REMB, and report transport-wide arrival times with TWCC. All packets
//! are then concatenated with a sender report and parsed back as one compound
//! RTCP packet. No network is used.
//!
//!   rtc-zig run ch07/05_rtcp_feedback
//!   rtc-zig run ch07/05_rtcp_feedback -- --out feedback.bin

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const rtcp = @import("../../rtc/rtcp.zig");
const rtcp_fb = @import("../../rtc/rtcp_fb.zig");
const hex = @import("../../common/hex.zig");

const sender_ssrc: u32 = 0xdead_beef;
const video_ssrc: u32 = 0x1122_3344;
const audio_ssrc: u32 = 0x5566_7788;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    // --- Generic NACK -----------------------------------------------------
    const lost = [_]u16{ 1004, 1005, 1007, 1018 };
    const pairs = try rtcp_fb.packNack(ctx.gpa, &lost);
    defer ctx.gpa.free(pairs);
    const nack = try rtcp_fb.buildNack(ctx.gpa, sender_ssrc, video_ssrc, pairs);
    defer ctx.gpa.free(nack);

    try ctx.stdout.print("NACK: {d} lost packets -> {d} PID/BLP pair(s), {d} bytes\n", .{
        lost.len,
        pairs.len,
        nack.len,
    });
    for (pairs) |pair| {
        try ctx.stdout.print("  pid {d}  blp 0x{x:0>4}\n", .{ pair.pid, pair.blp });
    }
    const expanded = try rtcp_fb.expandNack(ctx.gpa, pairs);
    defer ctx.gpa.free(expanded);
    try ctx.stdout.writeAll("  sender retransmits:");
    for (expanded) |sequence| try ctx.stdout.print(" {d}", .{sequence});
    try ctx.stdout.writeByte('\n');

    // --- PLI and FIR ------------------------------------------------------
    const pli = try rtcp_fb.buildPli(ctx.gpa, sender_ssrc, video_ssrc);
    defer ctx.gpa.free(pli);

    const fir_entries = [_]rtcp_fb.FirEntry{
        .{ .ssrc = video_ssrc, .sequence = 12 },
        .{ .ssrc = audio_ssrc, .sequence = 3 },
    };
    const fir = try rtcp_fb.buildFir(ctx.gpa, sender_ssrc, &fir_entries);
    defer ctx.gpa.free(fir);

    try ctx.stdout.print("\nPLI: {d} bytes (key frame for 0x{x:0>8})\n", .{ pli.len, video_ssrc });
    try ctx.stdout.print("FIR: {d} bytes, {d} targets\n", .{ fir.len, fir_entries.len });
    for (fir_entries) |entry| {
        try ctx.stdout.print("  ssrc 0x{x:0>8}  sequence {d}\n", .{ entry.ssrc, entry.sequence });
    }

    // --- REMB -------------------------------------------------------------
    const remb_ssrcs = [_]u32{ video_ssrc, audio_ssrc };
    const target_bitrate: u64 = 1_200_000;
    const remb = try rtcp_fb.buildRemb(ctx.gpa, sender_ssrc, target_bitrate, &remb_ssrcs);
    defer ctx.gpa.free(remb);

    const encoded = rtcp_fb.encodeBitrate(target_bitrate);
    try ctx.stdout.print("\nREMB: {d} bytes, target {d} bit/s\n", .{ remb.len, target_bitrate });
    try ctx.stdout.print("  exponent {d}, mantissa {d} -> {d} bit/s\n", .{
        encoded.exponent,
        encoded.mantissa,
        @as(u64, encoded.mantissa) << encoded.exponent,
    });
    for (remb_ssrcs) |ssrc| {
        try ctx.stdout.print("  ssrc 0x{x:0>8}\n", .{ssrc});
    }

    // --- Transport-wide CC ------------------------------------------------
    const packet_count: usize = 60;
    var statuses: std.ArrayList(u8) = .empty;
    defer statuses.deinit(ctx.gpa);
    var deltas: std.ArrayList(i32) = .empty;
    defer deltas.deinit(ctx.gpa);

    var dropped: usize = 0;
    for (0..packet_count) |index| {
        if (index >= 10 and index <= 13 or index == 37) {
            try statuses.append(ctx.gpa, rtcp_fb.twcc_status.not_received);
            dropped += 1;
            continue;
        }
        if (index == 30) {
            // A 100 ms gap forces the 16-bit delta encoding.
            try statuses.append(ctx.gpa, rtcp_fb.twcc_status.large_delta);
            try deltas.append(ctx.gpa, 400);
            continue;
        }
        try statuses.append(ctx.gpa, rtcp_fb.twcc_status.small_delta);
        try deltas.append(ctx.gpa, 4);
    }

    const twcc = try rtcp_fb.buildTwcc(ctx.gpa, .{
        .sender_ssrc = sender_ssrc,
        .media_ssrc = video_ssrc,
        .base_sequence = 5000,
        .reference_time = 3000,
        .feedback_packet_count = 7,
        .statuses = statuses.items,
        .deltas = deltas.items,
    });
    defer ctx.gpa.free(twcc);

    try ctx.stdout.print("\nTWCC: {d} bytes for {d} packets ({d} lost, {d} received)\n", .{
        twcc.len,
        packet_count,
        dropped,
        packet_count - dropped,
    });
    try ctx.stdout.print("  per packet: {d}.{d:0>2} bytes\n", .{
        twcc.len / packet_count,
        (twcc.len * 100 / packet_count) % 100,
    });

    // --- Compound packet --------------------------------------------------
    const sr = try rtcp.buildSenderReport(ctx.gpa, .{
        .sender_ssrc = sender_ssrc,
        .packet_count = 1500,
        .octet_count = 900_000,
    });
    defer ctx.gpa.free(sr);
    const sdes = try rtcp.buildSdesCname(ctx.gpa, sender_ssrc, "zig@example");
    defer ctx.gpa.free(sdes);

    const parts = [_][]const u8{ sr, sdes, nack, pli, fir, remb, twcc };
    const compound = try rtcp.concatenate(ctx.gpa, &parts);
    defer ctx.gpa.free(compound);

    const packets = try rtcp.parseCompound(ctx.gpa, compound);
    defer rtcp.deinitPackets(ctx.gpa, packets);

    try ctx.stdout.print("\nCompound: {d} bytes, {d} packets\n", .{ compound.len, packets.len });
    for (packets, 0..) |packet, index| {
        if (rtcp_fb.parse(packet)) |feedback| {
            try ctx.stdout.print("  {d}: PT {d} FMT {d:>2}  {s:<5} {d} bytes\n", .{
                index,
                packet.payload_type,
                packet.count,
                kindName(feedback.kind),
                packet.data.len,
            });
        } else {
            try ctx.stdout.print("  {d}: PT {d} FMT {d:>2}  other {d} bytes\n", .{
                index,
                packet.payload_type,
                packet.count,
                packet.data.len,
            });
        }
    }

    var parsed_twcc = (try rtcp_fb.parseTwcc(ctx.gpa, packets[6])).?;
    defer parsed_twcc.deinit(ctx.gpa);
    const last_index: usize = parsed_twcc.statuses.len - 1;
    if (parsed_twcc.arrivalOffset(last_index)) |offset| {
        const micros = offset * @as(i64, rtcp_fb.delta_unit_us);
        const millis = @as(f64, @floatFromInt(micros)) / 1000.0;
        try ctx.stdout.print("TWCC decoded: base {d}, ref {d} x 64 ms, last arrival +{d:.3} ms\n", .{
            parsed_twcc.base_sequence,
            parsed_twcc.reference_time,
            millis,
        });
    }

    try ctx.stdout.writeAll("\nNACK hex:\n");
    try hex.write(ctx.stdout, nack, .{ .style = .xxd, .width = 16 });
    try ctx.stdout.writeAll("REMB hex:\n");
    try hex.write(ctx.stdout, remb, .{ .style = .xxd, .width = 16 });

    if (args.value(argv, "--out")) |path| try writeFile(ctx, path, compound);
}

fn kindName(kind: rtcp_fb.Kind) []const u8 {
    return switch (kind) {
        .generic_nack => "NACK",
        .pli => "PLI",
        .fir => "FIR",
        .remb => "REMB",
        .twcc => "TWCC",
        .other => "other",
    };
}

fn writeFile(ctx: Context, path: []const u8, data: []const u8) !void {
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err| {
        try ctx.stdout.print("cannot write '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };
    try ctx.stdout.print("wrote  : {s} ({d} bytes)\n", .{ path, data.len });
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Build NACK, PLI, FIR, REMB and TWCC feedback and parse a compound
        \\packet that also contains a sender report and SDES.
        \\
        \\Usage:
        \\  rtc-zig run ch07/05_rtcp_feedback [options]
        \\
        \\Options:
        \\  --out <path>    Write the compound RTCP packet
        \\
    );
}
