//! RTCP compound packet parsing and SR/RR/SDES serialization (RFC 3550).
//!
//! Supported packets: sender report (200), receiver report (201), SDES (202)
//! and BYE (203). SR/RR report blocks and the SDES CNAME item are decoded;
//! other SDES items are skipped. Compound packets are just a sequence of these
//! packets, so `parseCompound` returns a slice of views into the input.

const std = @import("std");

pub const packet_type = struct {
    pub const sender_report: u8 = 200;
    pub const receiver_report: u8 = 201;
    pub const sdes: u8 = 202;
    pub const bye: u8 = 203;
    pub const app: u8 = 204;
};

pub const Error = error{
    Truncated,
    InvalidVersion,
    InvalidLength,
    TooLarge,
} || std.mem.Allocator.Error;

pub const Packet = struct {
    payload_type: u8,
    count: u5,
    /// Full packet, including its 4-byte header.
    data: []const u8,
    padding_len: u8 = 0,
};

pub fn parseCompound(gpa: std.mem.Allocator, data: []const u8) Error![]Packet {
    var list: std.ArrayList(Packet) = .empty;
    errdefer list.deinit(gpa);

    var offset: usize = 0;
    while (offset < data.len) {
        if (offset + 4 > data.len) return error.Truncated;
        const version = data[offset] >> 6;
        if (version != 2) return error.InvalidVersion;

        const length_words = try readU16(data, offset + 2);
        const length = (@as(usize, length_words) + 1) * 4;
        if (length < 4 or offset + length > data.len) return error.Truncated;

        var padding_len: u8 = 0;
        if ((data[offset] & 0x20) != 0) {
            padding_len = data[offset + length - 1];
            if (padding_len == 0 or padding_len > length - 4) return error.InvalidLength;
        }

        try list.append(gpa, .{
            .payload_type = data[offset + 1],
            .count = @intCast(data[offset] & 0x1F),
            .data = data[offset..][0..length],
            .padding_len = padding_len,
        });
        offset += length;
    }

    return list.toOwnedSlice(gpa);
}

pub fn deinitPackets(gpa: std.mem.Allocator, packets: []Packet) void {
    gpa.free(packets);
}

pub const ReportBlock = struct {
    ssrc: u32,
    fraction_lost: u8,
    cumulative_lost: i32,
    extended_highest_sequence: u32,
    jitter: u32,
    last_sender_report: u32,
    delay_since_last_sender_report: u32,
};

pub const SenderReport = struct {
    sender_ssrc: u32,
    ntp_msw: u32,
    ntp_lsw: u32,
    rtp_timestamp: u32,
    packet_count: u32,
    octet_count: u32,
};

pub fn senderReport(packet: Packet) ?SenderReport {
    if (packet.payload_type != packet_type.sender_report or packet.data.len < 28) return null;
    return .{
        .sender_ssrc = readU32Unchecked(packet.data, 4),
        .ntp_msw = readU32Unchecked(packet.data, 8),
        .ntp_lsw = readU32Unchecked(packet.data, 12),
        .rtp_timestamp = readU32Unchecked(packet.data, 16),
        .packet_count = readU32Unchecked(packet.data, 20),
        .octet_count = readU32Unchecked(packet.data, 24),
    };
}

pub fn reportBlock(packet: Packet, index: usize) ?ReportBlock {
    const base: usize = switch (packet.payload_type) {
        packet_type.sender_report => 28,
        packet_type.receiver_report => 8,
        else => return null,
    };
    const offset = base + index * 24;
    if (offset + 24 > packet.data.len) return null;

    const data = packet.data;
    const raw_lost = (@as(u32, data[offset + 5]) << 16) |
        (@as(u32, data[offset + 6]) << 8) |
        @as(u32, data[offset + 7]);
    const cumulative_lost: i32 = if ((raw_lost & 0x80_0000) != 0)
        @as(i32, @intCast(raw_lost)) - 0x100_0000
    else
        @intCast(raw_lost);

    return .{
        .ssrc = readU32Unchecked(data, offset),
        .fraction_lost = data[offset + 4],
        .cumulative_lost = cumulative_lost,
        .extended_highest_sequence = readU32Unchecked(data, offset + 8),
        .jitter = readU32Unchecked(data, offset + 12),
        .last_sender_report = readU32Unchecked(data, offset + 16),
        .delay_since_last_sender_report = readU32Unchecked(data, offset + 20),
    };
}

pub const SdesChunk = struct {
    ssrc: u32,
    cname: ?[]const u8,
};

pub const Sdes = struct {
    chunks: []SdesChunk,

    pub fn deinit(self: *Sdes, gpa: std.mem.Allocator) void {
        gpa.free(self.chunks);
        self.* = undefined;
    }
};

pub fn parseSdes(gpa: std.mem.Allocator, packet: Packet) Error!Sdes {
    if (packet.payload_type != packet_type.sdes) return error.InvalidLength;

    var chunks: std.ArrayList(SdesChunk) = .empty;
    errdefer chunks.deinit(gpa);

    var offset: usize = 4;
    while (offset < packet.data.len) {
        if (offset + 4 > packet.data.len) break;
        const ssrc = readU32Unchecked(packet.data, offset);
        offset += 4;

        var cname: ?[]const u8 = null;
        var ended = false;
        while (offset < packet.data.len) {
            const item_type = packet.data[offset];
            offset += 1;
            if (item_type == 0) {
                ended = true;
                break;
            }
            if (offset >= packet.data.len) return error.Truncated;
            const item_length = packet.data[offset];
            offset += 1;
            if (offset + item_length > packet.data.len) return error.Truncated;
            if (item_type == 1) cname = packet.data[offset..][0..item_length];
            offset += item_length;
        }
        if (!ended) return error.Truncated;

        try chunks.append(gpa, .{ .ssrc = ssrc, .cname = cname });
        offset = (offset + 3) & ~@as(usize, 3);
    }

    return .{ .chunks = try chunks.toOwnedSlice(gpa) };
}

pub const SenderReportInput = struct {
    sender_ssrc: u32 = 0,
    ntp_msw: u32 = 0,
    ntp_lsw: u32 = 0,
    rtp_timestamp: u32 = 0,
    packet_count: u32 = 0,
    octet_count: u32 = 0,
    reports: []const ReportBlock = &.{},
};

pub fn buildSenderReport(gpa: std.mem.Allocator, input: SenderReportInput) Error![]u8 {
    if (input.reports.len > 31) return error.TooLarge;

    const length = 28 + input.reports.len * 24;
    const message = try gpa.alloc(u8, length);
    errdefer gpa.free(message);

    message[0] = 0x80 | @as(u8, @intCast(input.reports.len));
    message[1] = packet_type.sender_report;
    std.mem.writeInt(u16, message[2..4], @intCast(length / 4 - 1), .big);

    std.mem.writeInt(u32, message[4..8], input.sender_ssrc, .big);
    std.mem.writeInt(u32, message[8..12], input.ntp_msw, .big);
    std.mem.writeInt(u32, message[12..16], input.ntp_lsw, .big);
    std.mem.writeInt(u32, message[16..20], input.rtp_timestamp, .big);
    std.mem.writeInt(u32, message[20..24], input.packet_count, .big);
    std.mem.writeInt(u32, message[24..28], input.octet_count, .big);

    writeReportBlocks(message[28..], input.reports);
    return message;
}

fn writeReportBlocks(dest: []u8, reports: []const ReportBlock) void {
    var offset: usize = 0;
    for (reports) |report| {
        std.mem.writeInt(u32, dest[offset..][0..4], report.ssrc, .big);
        dest[offset + 4] = report.fraction_lost;
        const lost: u32 = @bitCast(report.cumulative_lost);
        dest[offset + 5] = @truncate(lost >> 16);
        dest[offset + 6] = @truncate(lost >> 8);
        dest[offset + 7] = @truncate(lost);
        std.mem.writeInt(u32, dest[offset + 8 ..][0..4], report.extended_highest_sequence, .big);
        std.mem.writeInt(u32, dest[offset + 12 ..][0..4], report.jitter, .big);
        std.mem.writeInt(u32, dest[offset + 16 ..][0..4], report.last_sender_report, .big);
        std.mem.writeInt(u32, dest[offset + 20 ..][0..4], report.delay_since_last_sender_report, .big);
        offset += 24;
    }
}

pub const ReceiverReportInput = struct {
    /// SSRC of the receiver sending this report.
    reporter_ssrc: u32 = 0,
    reports: []const ReportBlock = &.{},
};

/// Builds an RTCP Receiver Report (PT 201). The header is 8 bytes and each
/// report block is the same 24-byte layout the sender report uses.
pub fn buildReceiverReport(gpa: std.mem.Allocator, input: ReceiverReportInput) Error![]u8 {
    if (input.reports.len > 31) return error.TooLarge;

    const length = 8 + input.reports.len * 24;
    const message = try gpa.alloc(u8, length);
    errdefer gpa.free(message);

    message[0] = 0x80 | @as(u8, @intCast(input.reports.len));
    message[1] = packet_type.receiver_report;
    std.mem.writeInt(u16, message[2..4], @intCast(length / 4 - 1), .big);
    std.mem.writeInt(u32, message[4..8], input.reporter_ssrc, .big);

    writeReportBlocks(message[8..], input.reports);
    return message;
}

pub fn buildSdesCname(gpa: std.mem.Allocator, ssrc: u32, cname: []const u8) Error![]u8 {
    if (cname.len > 255) return error.TooLarge;

    const chunk_length = 4 + 2 + cname.len + 1;
    const padded_chunk = (chunk_length + 3) & ~@as(usize, 3);
    const length = 4 + padded_chunk;

    const message = try gpa.alloc(u8, length);
    errdefer gpa.free(message);
    @memset(message, 0);

    message[0] = 0x81;
    message[1] = packet_type.sdes;
    std.mem.writeInt(u16, message[2..4], @intCast(length / 4 - 1), .big);
    std.mem.writeInt(u32, message[4..8], ssrc, .big);
    message[8] = 1;
    message[9] = @intCast(cname.len);
    @memcpy(message[10..][0..cname.len], cname);
    message[10 + cname.len] = 0;

    return message;
}

/// Concatenates already-built RTCP packets into one compound packet.
pub fn concatenate(gpa: std.mem.Allocator, packets: []const []const u8) Error![]u8 {
    var total: usize = 0;
    for (packets) |packet| total += packet.len;

    const message = try gpa.alloc(u8, total);
    errdefer gpa.free(message);

    var offset: usize = 0;
    for (packets) |packet| {
        @memcpy(message[offset..][0..packet.len], packet);
        offset += packet.len;
    }
    return message;
}

fn readU16(data: []const u8, offset: usize) Error!u16 {
    if (offset + 2 > data.len) return error.Truncated;
    return std.mem.readInt(u16, data[offset..][0..2], .big);
}

fn readU32Unchecked(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .big);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "sender report round trips" {
    const gpa = std.testing.allocator;
    const reports = [_]ReportBlock{
        .{
            .ssrc = 0x1122_3344,
            .fraction_lost = 25,
            .cumulative_lost = -3,
            .extended_highest_sequence = 0x0001_00ff,
            .jitter = 120,
            .last_sender_report = 0xaaaa_bbbb,
            .delay_since_last_sender_report = 300,
        },
    };
    const message = try buildSenderReport(gpa, .{
        .sender_ssrc = 0xdead_beef,
        .ntp_msw = 0xe000_0000,
        .ntp_lsw = 0x8000_0000,
        .rtp_timestamp = 90_000,
        .packet_count = 123,
        .octet_count = 4567,
        .reports = &reports,
    });
    defer gpa.free(message);

    const packets = try parseCompound(gpa, message);
    defer deinitPackets(gpa, packets);
    try std.testing.expectEqual(@as(usize, 1), packets.len);

    const sr = senderReport(packets[0]).?;
    try std.testing.expectEqual(@as(u32, 0xdead_beef), sr.sender_ssrc);
    try std.testing.expectEqual(@as(u32, 90_000), sr.rtp_timestamp);
    try std.testing.expectEqual(@as(u32, 123), sr.packet_count);
    try std.testing.expectEqual(@as(u32, 4567), sr.octet_count);

    const block = reportBlock(packets[0], 0).?;
    try std.testing.expectEqual(reports[0].ssrc, block.ssrc);
    try std.testing.expectEqual(reports[0].fraction_lost, block.fraction_lost);
    try std.testing.expectEqual(reports[0].cumulative_lost, block.cumulative_lost);
    try std.testing.expectEqual(reports[0].extended_highest_sequence, block.extended_highest_sequence);
    try std.testing.expectEqual(reports[0].jitter, block.jitter);
}

test "receiver report round trips as a compound packet" {
    const gpa = std.testing.allocator;
    const reports = [_]ReportBlock{
        .{
            .ssrc = 0x0102_0304,
            .fraction_lost = 64,
            .cumulative_lost = -2,
            .extended_highest_sequence = 9,
            .jitter = 480,
            .last_sender_report = 0,
            .delay_since_last_sender_report = 0,
        },
    };
    const message = try buildReceiverReport(gpa, .{
        .reporter_ssrc = 0x5566_7788,
        .reports = &reports,
    });
    defer gpa.free(message);

    try std.testing.expectEqual(packet_type.receiver_report, message[1]);
    try std.testing.expectEqual(@as(usize, 32), message.len);

    const packets = try parseCompound(gpa, message);
    defer deinitPackets(gpa, packets);
    try std.testing.expectEqual(@as(usize, 1), packets.len);
    try std.testing.expectEqual(@as(u32, 0x5566_7788), readU32Unchecked(packets[0].data, 4));
    try std.testing.expect(senderReport(packets[0]) == null);

    const block = reportBlock(packets[0], 0).?;
    try std.testing.expectEqual(reports[0].ssrc, block.ssrc);
    try std.testing.expectEqual(reports[0].fraction_lost, block.fraction_lost);
    try std.testing.expectEqual(reports[0].cumulative_lost, block.cumulative_lost);
    try std.testing.expectEqual(reports[0].extended_highest_sequence, block.extended_highest_sequence);
    try std.testing.expectEqual(reports[0].jitter, block.jitter);

    // Two reports make the length field 8 + 48 bytes.
    const two = [_]ReportBlock{ reports[0], reports[0] };
    const longer = try buildReceiverReport(gpa, .{ .reporter_ssrc = 1, .reports = &two });
    defer gpa.free(longer);
    try std.testing.expectEqual(@as(usize, 56), longer.len);
    try std.testing.expectEqual(@as(u16, 13), (@as(u16, longer[2]) << 8) | @as(u16, longer[3]));
    try std.testing.expectEqual(@as(u8, 2), longer[0] & 0x1f);
}

test "compound SR + SDES parses CNAME" {
    const gpa = std.testing.allocator;
    const sr = try buildSenderReport(gpa, .{ .sender_ssrc = 7 });
    defer gpa.free(sr);
    const sdes = try buildSdesCname(gpa, 7, "zig@example");
    defer gpa.free(sdes);

    const parts = [_][]const u8{ sr, sdes };
    const compound = try concatenate(gpa, &parts);
    defer gpa.free(compound);

    const packets = try parseCompound(gpa, compound);
    defer deinitPackets(gpa, packets);
    try std.testing.expectEqual(@as(usize, 2), packets.len);
    try std.testing.expectEqual(packet_type.sender_report, packets[0].payload_type);
    try std.testing.expectEqual(packet_type.sdes, packets[1].payload_type);

    var chunks = try parseSdes(gpa, packets[1]);
    defer chunks.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), chunks.chunks.len);
    try std.testing.expectEqual(@as(u32, 7), chunks.chunks[0].ssrc);
    try std.testing.expectEqualStrings("zig@example", chunks.chunks[0].cname.?);
}

test "rejects a malformed compound packet" {
    const gpa = std.testing.allocator;
    const bad = [_]u8{ 0x80, 202, 0x00, 0x05, 0, 0, 0, 0 };
    try std.testing.expectError(error.Truncated, parseCompound(gpa, &bad));

    const bad_version = [_]u8{ 0x40, 200, 0x00, 0x00 };
    try std.testing.expectError(error.InvalidVersion, parseCompound(gpa, &bad_version));
}
