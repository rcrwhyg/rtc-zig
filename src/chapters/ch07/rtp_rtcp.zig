//! RTP and RTCP round trip (book ch07 / 7.4).
//!
//! Builds one RTP packet with CSRCs and a header extension, then a compound
//! RTCP packet containing a sender report and an SDES CNAME. Both are parsed
//! back and printed. No network is used.
//!
//!   rtc-zig run ch07/04_rtp_rtcp
//!   rtc-zig run ch07/04_rtp_rtcp -- --out-rtp rtp.bin --out-rtcp rtcp.bin

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const rtp = @import("../../rtc/rtp.zig");
const rtcp = @import("../../rtc/rtcp.zig");
const hex = @import("../../common/hex.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const csrc = [_]u32{ 0x1111_2222, 0x3333_4444 };
    const extension = [_]u8{ 0x10, 0xaa, 0x20, 0xbb };
    const payload = "hello rtp payload";
    const header = rtp.Header{
        .marker = true,
        .payload_type = 111,
        .sequence = 42,
        .timestamp = 90_000,
        .ssrc = 0xdead_beef,
        .csrc = &csrc,
        .extension = true,
        .extension_profile = 0xBEDE,
        .extension_data = &extension,
    };

    const rtp_packet = try rtp.build(ctx.gpa, header, payload);
    defer ctx.gpa.free(rtp_packet);

    var parsed_rtp = try rtp.parse(ctx.gpa, rtp_packet);
    defer parsed_rtp.deinit(ctx.gpa);

    try ctx.stdout.print("RTP packet: {d} bytes\n", .{rtp_packet.len});
    try ctx.stdout.print("  marker  : {s}\n", .{if (parsed_rtp.marker) "yes" else "no"});
    try ctx.stdout.print("  pt      : {d}\n", .{parsed_rtp.payload_type});
    try ctx.stdout.print("  seq     : {d}\n", .{parsed_rtp.sequence});
    try ctx.stdout.print("  ts      : {d}\n", .{parsed_rtp.timestamp});
    try ctx.stdout.print("  ssrc    : 0x{x:0>8}\n", .{parsed_rtp.ssrc});
    try ctx.stdout.print("  csrc    : {d}", .{parsed_rtp.csrc.len});
    for (parsed_rtp.csrc) |value| try ctx.stdout.print(" 0x{x:0>8}", .{value});
    try ctx.stdout.writeByte('\n');
    try ctx.stdout.print("  ext     : profile 0x{x:0>4}, {d} bytes\n", .{
        parsed_rtp.extension_profile.?,
        parsed_rtp.extension_data.len,
    });
    try ctx.stdout.print("  payload : ", .{});
    try ctx.stdout.writeAll(parsed_rtp.payload);
    try ctx.stdout.writeByte('\n');
    try ctx.stdout.writeAll("hex:\n");
    try hex.write(ctx.stdout, rtp_packet, .{ .style = .xxd, .width = 16 });

    const report = rtcp.ReportBlock{
        .ssrc = 0x1122_3344,
        .fraction_lost = 25,
        .cumulative_lost = -3,
        .extended_highest_sequence = 0x0001_00ff,
        .jitter = 120,
        .last_sender_report = 0xaabb_ccdd,
        .delay_since_last_sender_report = 300,
    };
    const sr = try rtcp.buildSenderReport(ctx.gpa, .{
        .sender_ssrc = 0xdead_beef,
        .ntp_msw = 0xe000_0000,
        .ntp_lsw = 0x8000_0000,
        .rtp_timestamp = 90_000,
        .packet_count = 123,
        .octet_count = 4567,
        .reports = &.{report},
    });
    defer ctx.gpa.free(sr);
    const sdes = try rtcp.buildSdesCname(ctx.gpa, 0xdead_beef, "zig@example");
    defer ctx.gpa.free(sdes);

    const parts = [_][]const u8{ sr, sdes };
    const compound = try rtcp.concatenate(ctx.gpa, &parts);
    defer ctx.gpa.free(compound);

    const packets = try rtcp.parseCompound(ctx.gpa, compound);
    defer rtcp.deinitPackets(ctx.gpa, packets);

    try ctx.stdout.print("\nRTCP compound: {d} bytes, {d} packets\n", .{
        compound.len,
        packets.len,
    });
    for (packets, 0..) |packet, index| {
        try ctx.stdout.print("  packet {d}: type {d}, count {d}, {d} bytes\n", .{
            index,
            packet.payload_type,
            packet.count,
            packet.data.len,
        });
    }

    const sender = rtcp.senderReport(packets[0]).?;
    try ctx.stdout.print("\nSR sender 0x{x:0>8}, packets {d}, octets {d}\n", .{
        sender.sender_ssrc,
        sender.packet_count,
        sender.octet_count,
    });
    const block = rtcp.reportBlock(packets[0], 0).?;
    try ctx.stdout.print("  report 0x{x:0>8}: fraction {d}, lost {d}, jitter {d}\n", .{
        block.ssrc,
        block.fraction_lost,
        block.cumulative_lost,
        block.jitter,
    });

    var chunks = try rtcp.parseSdes(ctx.gpa, packets[1]);
    defer chunks.deinit(ctx.gpa);
    for (chunks.chunks) |chunk| {
        try ctx.stdout.print("SDES  0x{x:0>8}: CNAME {s}\n", .{
            chunk.ssrc,
            chunk.cname orelse "(none)",
        });
    }

    try ctx.stdout.writeAll("RTCP hex:\n");
    try hex.write(ctx.stdout, compound, .{ .style = .xxd, .width = 16 });

    if (args.value(argv, "--out-rtp")) |out| try writeFile(ctx, out, rtp_packet);
    if (args.value(argv, "--out-rtcp")) |out| try writeFile(ctx, out, compound);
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
        \\Build and parse one RTP packet and a compound RTCP SR + SDES packet.
        \\
        \\Usage:
        \\  rtc-zig run ch07/04_rtp_rtcp [options]
        \\
        \\Options:
        \\  --out-rtp <path>    Write the RTP packet
        \\  --out-rtcp <path>   Write the compound RTCP packet
        \\
    );
}
