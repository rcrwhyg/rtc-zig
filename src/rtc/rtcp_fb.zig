//! RTCP feedback messages (RTP/AVPF).
//!
//! Every packet here shares the RFC 4585 common feedback header: the RTCP
//! header is followed by the SSRC of the packet sender and the SSRC the
//! feedback refers to, and the feedback control information (FCI) starts at
//! offset 12.
//!
//!   RTPFB 1  | PT 205 | Generic NACK      | RFC 4585 6.2.1
//!   RTPFB 15 | PT 205 | Transport-wide CC | draft-holmer-rmcat-transport-wide-cc-extensions-01
//!   PSFB 1   | PT 206 | PLI               | RFC 4585 6.3.1
//!   PSFB 4   | PT 206 | FIR               | RFC 5104 4.3.1
//!   PSFB 15  | PT 206 | REMB              | draft-alvestrand-rmcat-remb-03
//!
//! RFC 8888 (CCFB, RTPFB 11) is the standard-track alternative to the
//! transport-wide draft. It is not implemented: WebRTC deploys the draft and
//! the ch8 lesson group needs a single, testable feedback format.
//!
//! All lengths are in bytes. Casting is explicit where the wire field is
//! narrower than the Zig type.

const std = @import("std");
const rtcp = @import("rtcp.zig");

/// RTCP payload types for feedback. These are the RFC 4585 values; the
/// start of the range is reserved for feedback in the RTP/AVPF profile.
pub const pt = struct {
    pub const rtp_feedback: u8 = 205;
    pub const payload_feedback: u8 = 206;
};

/// Feedback message types (the 5-bit `count` field of the RTCP header).
pub const format = struct {
    pub const generic_nack: u5 = 1;
    pub const pli: u5 = 1;
    pub const fir: u5 = 4;
    pub const twcc: u5 = 15;
    pub const remb: u5 = 15;
};

pub const Error = error{
    Truncated,
    InvalidLength,
    InvalidFeedback,
    TooLarge,
} || std.mem.Allocator.Error;

pub const Kind = enum {
    generic_nack,
    pli,
    fir,
    remb,
    twcc,
    /// A feedback packet whose (PT, FMT) pair this module does not decode.
    other,
};

pub const Feedback = struct {
    kind: Kind,
    payload_type: u8,
    format: u5,
    sender_ssrc: u32,
    media_ssrc: u32,
    /// Feedback control information, with RTCP padding removed.
    fci: []const u8,
};

/// Classifies one already-parsed RTCP packet. Returns null when the packet is
/// not a feedback message (wrong payload type or shorter than the common
/// header).
pub fn parse(packet: rtcp.Packet) ?Feedback {
    const data = packet.data;
    if (packet.payload_type != pt.rtp_feedback and packet.payload_type != pt.payload_feedback) return null;
    if (data.len < 12) return null;

    const end = data.len - packet.padding_len;
    if (end < 12) return null;

    const sender_ssrc = std.mem.readInt(u32, data[4..8], .big);
    const media_ssrc = std.mem.readInt(u32, data[8..12], .big);
    const fci = data[12..end];

    var kind: Kind = .other;
    if (packet.payload_type == pt.rtp_feedback) {
        if (packet.count == format.generic_nack) {
            kind = .generic_nack;
        } else if (packet.count == format.twcc) {
            kind = .twcc;
        }
    } else {
        if (packet.count == format.pli) {
            kind = .pli;
        } else if (packet.count == format.fir) {
            kind = .fir;
        } else if (packet.count == format.remb and fci.len >= 4 and std.mem.eql(u8, fci[0..4], "REMB")) {
            kind = .remb;
        }
    }

    return .{
        .kind = kind,
        .payload_type = packet.payload_type,
        .format = packet.count,
        .sender_ssrc = sender_ssrc,
        .media_ssrc = media_ssrc,
        .fci = fci,
    };
}

fn allocPacket(
    gpa: std.mem.Allocator,
    payload_type: u8,
    format_value: u5,
    sender_ssrc: u32,
    media_ssrc: u32,
    fci_len: usize,
) Error![]u8 {
    if (fci_len % 4 != 0) return error.InvalidLength;
    const length = 12 + fci_len;
    if (length / 4 - 1 > 0xFFFF) return error.TooLarge;

    const out = try gpa.alloc(u8, length);
    @memset(out, 0);
    out[0] = 0x80 | @as(u8, @intCast(format_value));
    out[1] = payload_type;
    std.mem.writeInt(u16, out[2..4], @intCast(length / 4 - 1), .big);
    std.mem.writeInt(u32, out[4..8], sender_ssrc, .big);
    std.mem.writeInt(u32, out[8..12], media_ssrc, .big);
    return out;
}

// ---------------------------------------------------------------------------
// Generic NACK (RFC 4585 6.2.1)
// ---------------------------------------------------------------------------

/// One PID/BLP pair. `blp` bit N marks PID+N+1 as lost as well.
pub const NackPair = struct {
    pid: u16,
    blp: u16 = 0,
};

pub fn buildNack(
    gpa: std.mem.Allocator,
    sender_ssrc: u32,
    media_ssrc: u32,
    pairs: []const NackPair,
) Error![]u8 {
    const out = try allocPacket(gpa, pt.rtp_feedback, format.generic_nack, sender_ssrc, media_ssrc, pairs.len * 4);
    for (pairs, 0..) |pair, index| {
        const offset = 12 + index * 4;
        std.mem.writeInt(u16, out[offset..][0..2], pair.pid, .big);
        std.mem.writeInt(u16, out[offset + 2 ..][0..2], pair.blp, .big);
    }
    return out;
}

pub fn parseNack(gpa: std.mem.Allocator, packet: rtcp.Packet) Error![]NackPair {
    const feedback = parse(packet) orelse return error.InvalidFeedback;
    if (feedback.kind != .generic_nack) return error.InvalidFeedback;
    if (feedback.fci.len % 4 != 0) return error.InvalidLength;

    const count = feedback.fci.len / 4;
    const pairs = try gpa.alloc(NackPair, count);
    errdefer gpa.free(pairs);
    for (pairs, 0..) |*pair, index| {
        const offset = index * 4;
        pair.* = .{
            .pid = std.mem.readInt(u16, feedback.fci[offset..][0..2], .big),
            .blp = std.mem.readInt(u16, feedback.fci[offset + 2 ..][0..2], .big),
        };
    }
    return pairs;
}

/// Packs lost sequence numbers into PID/BLP pairs.
///
/// The input must be in ascending sequence order within a 16-bit window
/// (a reordering buffer normally guarantees this). Consecutive losses within
/// PID+16 share one pair; a gap larger than 16 starts a new pair. Duplicate
/// entries are ignored. The result preserves the set of lost packets, not
/// necessarily their order.
pub fn packNack(gpa: std.mem.Allocator, lost: []const u16) Error![]NackPair {
    var pairs: std.ArrayList(NackPair) = .empty;
    errdefer pairs.deinit(gpa);
    if (lost.len == 0) return pairs.toOwnedSlice(gpa);

    var pid = lost[0];
    var blp: u16 = 0;
    for (lost[1..]) |sequence| {
        const delta: u16 = sequence -% pid;
        if (delta == 0) continue;
        if (delta <= 16) {
            blp |= @as(u16, 1) << @as(u4, @intCast(delta - 1));
        } else {
            try pairs.append(gpa, .{ .pid = pid, .blp = blp });
            pid = sequence;
            blp = 0;
        }
    }
    try pairs.append(gpa, .{ .pid = pid, .blp = blp });
    return pairs.toOwnedSlice(gpa);
}

/// Expands PID/BLP pairs back into individual lost sequence numbers.
pub fn expandNack(gpa: std.mem.Allocator, pairs: []const NackPair) Error![]u16 {
    var total: usize = 0;
    for (pairs) |pair| total += 1 + @as(usize, @popCount(pair.blp));

    const out = try gpa.alloc(u16, total);
    var index: usize = 0;
    for (pairs) |pair| {
        out[index] = pair.pid;
        index += 1;
        var delta: u16 = 1;
        while (delta <= 16) : (delta += 1) {
            const mask: u16 = @as(u16, 1) << @as(u4, @intCast(delta - 1));
            if ((pair.blp & mask) != 0) {
                out[index] = pair.pid +% delta;
                index += 1;
            }
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// Picture Loss Indication (RFC 4585 6.3.1)
// ---------------------------------------------------------------------------

pub fn buildPli(gpa: std.mem.Allocator, sender_ssrc: u32, media_ssrc: u32) Error![]u8 {
    return allocPacket(gpa, pt.payload_feedback, format.pli, sender_ssrc, media_ssrc, 0);
}

// ---------------------------------------------------------------------------
// Full Intra Request (RFC 5104 4.3.1)
// ---------------------------------------------------------------------------

pub const FirEntry = struct {
    /// SSRC that must send a key frame.
    ssrc: u32,
    /// Command sequence number; wrap-around is expected.
    sequence: u8 = 0,
};

/// RFC 5104 requires the "SSRC of media source" field to be zero for FIR;
/// the target streams are listed in the FCI instead.
pub fn buildFir(gpa: std.mem.Allocator, sender_ssrc: u32, entries: []const FirEntry) Error![]u8 {
    const out = try allocPacket(gpa, pt.payload_feedback, format.fir, sender_ssrc, 0, entries.len * 8);
    for (entries, 0..) |entry, index| {
        const offset = 12 + index * 8;
        std.mem.writeInt(u32, out[offset..][0..4], entry.ssrc, .big);
        out[offset + 4] = entry.sequence;
        // offset+5..offset+8 stay zero, as reserved by the FCI layout.
    }
    return out;
}

pub fn parseFir(gpa: std.mem.Allocator, packet: rtcp.Packet) Error![]FirEntry {
    const feedback = parse(packet) orelse return error.InvalidFeedback;
    if (feedback.kind != .fir) return error.InvalidFeedback;
    if (feedback.fci.len % 8 != 0) return error.InvalidLength;

    const count = feedback.fci.len / 8;
    const entries = try gpa.alloc(FirEntry, count);
    errdefer gpa.free(entries);
    for (entries, 0..) |*entry, index| {
        const offset = index * 8;
        entry.* = .{
            .ssrc = std.mem.readInt(u32, feedback.fci[offset..][0..4], .big),
            .sequence = feedback.fci[offset + 4],
        };
    }
    return entries;
}

// ---------------------------------------------------------------------------
// Receiver Estimated Maximum Bitrate (REMB)
// ---------------------------------------------------------------------------

pub const Remb = struct {
    bitrate_bps: u64,
    exponent: u6,
    mantissa: u32,
    ssrcs: []u32,

    pub fn deinit(self: *Remb, gpa: std.mem.Allocator) void {
        gpa.free(self.ssrcs);
        self.* = undefined;
    }
};

/// Bitrate is carried as `mantissa << exponent`, with an 18-bit mantissa and
/// a 6-bit exponent. The encoder rounds up so the receiver's estimate is never
/// below the value the sender wanted to report.
pub fn encodeBitrate(value: u64) struct { exponent: u6, mantissa: u32 } {
    var exponent: u6 = 0;
    while (true) : (exponent += 1) {
        const mask: u64 = (@as(u64, 1) << @intCast(exponent)) - 1;
        const rounded = (value +| mask) >> @intCast(exponent);
        if (rounded <= 0x3_FFFF or exponent == 63) {
            return .{
                .exponent = exponent,
                .mantissa = @intCast(@min(rounded, 0x3_FFFF)),
            };
        }
    }
}

pub fn buildRemb(
    gpa: std.mem.Allocator,
    sender_ssrc: u32,
    bitrate_bps: u64,
    ssrcs: []const u32,
) Error![]u8 {
    if (ssrcs.len > 255) return error.TooLarge;

    const out = try allocPacket(gpa, pt.payload_feedback, format.remb, sender_ssrc, 0, 8 + ssrcs.len * 4);
    @memcpy(out[12..16], "REMB");
    out[16] = @intCast(ssrcs.len);

    const encoded = encodeBitrate(bitrate_bps);
    const word: u32 = (@as(u32, encoded.exponent) << 18) | encoded.mantissa;
    out[17] = @truncate(word >> 16);
    out[18] = @truncate(word >> 8);
    out[19] = @truncate(word);

    for (ssrcs, 0..) |ssrc, index| {
        std.mem.writeInt(u32, out[20 + index * 4 ..][0..4], ssrc, .big);
    }
    return out;
}

pub fn parseRemb(gpa: std.mem.Allocator, packet: rtcp.Packet) Error!?Remb {
    const feedback = parse(packet) orelse return null;
    if (feedback.kind != .remb) return null;
    if (feedback.fci.len < 8) return error.Truncated;

    const count: usize = feedback.fci[4];
    if (feedback.fci.len < 8 + count * 4) return error.Truncated;

    const word: u32 = (@as(u32, feedback.fci[5]) << 16) |
        (@as(u32, feedback.fci[6]) << 8) |
        feedback.fci[7];
    const exponent: u6 = @intCast((word >> 18) & 0x3F);
    const mantissa: u32 = word & 0x3_FFFF;
    const shift: u6 = @min(exponent, 63);
    const bitrate: u64 = @as(u64, mantissa) << shift;

    const ssrcs = try gpa.alloc(u32, count);
    errdefer gpa.free(ssrcs);
    for (ssrcs, 0..) |*ssrc, index| {
        ssrc.* = std.mem.readInt(u32, feedback.fci[8 + index * 4 ..][0..4], .big);
    }

    return .{
        .bitrate_bps = bitrate,
        .exponent = exponent,
        .mantissa = mantissa,
        .ssrcs = ssrcs,
    };
}

// ---------------------------------------------------------------------------
// Transport-wide congestion control (draft-holmer-rmcat-transport-wide-cc)
// ---------------------------------------------------------------------------

pub const twcc_status = struct {
    pub const not_received: u8 = 0;
    pub const small_delta: u8 = 1;
    pub const large_delta: u8 = 2;
};

/// Deltas are in units of 1/4 ms (250 us). The first delta in a feedback
/// packet is relative to `reference_time`, which counts 64 ms units; every
/// later delta is relative to the previous received packet.
pub const delta_unit_us: u32 = 250;
pub const reference_unit_ms: u32 = 64;

pub const TwccInput = struct {
    sender_ssrc: u32,
    media_ssrc: u32 = 0,
    base_sequence: u16,
    /// Signed 24-bit value counted in 64 ms units.
    reference_time: i32,
    feedback_packet_count: u8,
    /// One 2-bit symbol per packet, starting at `base_sequence`.
    statuses: []const u8,
    /// One entry per received packet (status 1 or 2), in status order.
    deltas: []const i32,
};

pub const Twcc = struct {
    base_sequence: u16,
    status_count: u16,
    reference_time: i32,
    feedback_packet_count: u8,
    statuses: []u8,
    /// Receive deltas in 1/4 ms units; zero for packets not received.
    deltas: []i32,

    pub fn deinit(self: *Twcc, gpa: std.mem.Allocator) void {
        gpa.free(self.statuses);
        gpa.free(self.deltas);
        self.* = undefined;
    }

    /// Accumulated arrival offset in 1/4 ms units from `reference_time`, or
    /// null when the packet at `index` was not received.
    pub fn arrivalOffset(self: Twcc, index: usize) ?i64 {
        if (index >= self.statuses.len) return null;
        var accumulated: i64 = 0;
        var i: usize = 0;
        while (i <= index) : (i += 1) {
            if (self.statuses[i] == twcc_status.not_received) continue;
            accumulated += self.deltas[i];
            if (i == index) return accumulated;
        }
        return null;
    }
};

pub fn buildTwcc(gpa: std.mem.Allocator, input: TwccInput) Error![]u8 {
    if (input.statuses.len > 0xFFFF) return error.TooLarge;

    var received: usize = 0;
    for (input.statuses) |symbol| {
        if (symbol > twcc_status.large_delta) return error.InvalidFeedback;
        if (symbol != twcc_status.not_received) received += 1;
    }
    if (input.deltas.len != received) return error.InvalidLength;

    var chunks: std.ArrayList(u16) = .empty;
    defer chunks.deinit(gpa);
    try encodeTwccChunks(gpa, &chunks, input.statuses);

    var delta_bytes: usize = 0;
    var consumed: usize = 0;
    for (input.statuses) |symbol| {
        switch (symbol) {
            twcc_status.not_received => {},
            twcc_status.small_delta => {
                const value = input.deltas[consumed];
                if (value < 0 or value > 255) return error.InvalidFeedback;
                delta_bytes += 1;
                consumed += 1;
            },
            twcc_status.large_delta => {
                const value = input.deltas[consumed];
                if (value < -32768 or value > 32767) return error.InvalidFeedback;
                delta_bytes += 2;
                consumed += 1;
            },
            else => return error.InvalidFeedback,
        }
    }

    const fci_len = 8 + chunks.items.len * 2 + delta_bytes;
    const padded = (fci_len + 3) & ~@as(usize, 3);
    const out = try allocPacket(gpa, pt.rtp_feedback, format.twcc, input.sender_ssrc, input.media_ssrc, padded);

    var offset: usize = 12;
    std.mem.writeInt(u16, out[offset..][0..2], input.base_sequence, .big);
    std.mem.writeInt(u16, out[offset + 2 ..][0..2], @intCast(input.statuses.len), .big);
    writeI24(out[offset + 4 ..][0..3], input.reference_time);
    out[offset + 7] = input.feedback_packet_count;
    offset += 8;

    for (chunks.items) |chunk| {
        std.mem.writeInt(u16, out[offset..][0..2], chunk, .big);
        offset += 2;
    }

    consumed = 0;
    for (input.statuses) |symbol| {
        switch (symbol) {
            twcc_status.not_received => {},
            twcc_status.small_delta => {
                out[offset] = @intCast(input.deltas[consumed]);
                offset += 1;
                consumed += 1;
            },
            twcc_status.large_delta => {
                const value: i16 = @intCast(input.deltas[consumed]);
                std.mem.writeInt(i16, out[offset..][0..2], value, .big);
                offset += 2;
                consumed += 1;
            },
            else => return error.InvalidFeedback,
        }
    }

    return out;
}

/// Emits run-length chunks, plus status vectors when a short, mixed window
/// makes them worthwhile. Vectors are only emitted for a full 14-symbol
/// (one bit each) or 7-symbol (two bits each) window, so the packet never has
/// to pad a chunk with phantom statuses.
fn encodeTwccChunks(gpa: std.mem.Allocator, chunks: *std.ArrayList(u16), statuses: []const u8) Error!void {
    var index: usize = 0;
    while (index < statuses.len) {
        var run: usize = 1;
        while (index + run < statuses.len and statuses[index + run] == statuses[index]) run += 1;

        if (run < 15 and statuses.len - index >= 14 and
            allBelow(statuses[index..][0..14], 2) and !allSame(statuses[index..][0..14]))
        {
            // One bit per symbol, 14 symbols.
            var word: u16 = 0x8000;
            for (statuses[index..][0..14], 0..) |symbol, slot| {
                if (symbol != 0) word |= @as(u16, 1) << @as(u4, @intCast(13 - slot));
            }
            try chunks.append(gpa, word);
            index += 14;
            continue;
        }

        if (run < 8 and statuses.len - index >= 7 and
            allBelow(statuses[index..][0..7], 4) and !allSame(statuses[index..][0..7]))
        {
            // Two bits per symbol, 7 symbols.
            var word: u16 = 0xC000;
            for (statuses[index..][0..7], 0..) |symbol, slot| {
                word |= @as(u16, symbol) << @as(u4, @intCast(12 - 2 * slot));
            }
            try chunks.append(gpa, word);
            index += 7;
            continue;
        }

        // Run-length chunk: 2-bit symbol in bits 14..13, 13-bit length.
        var remaining = run;
        while (remaining > 0) {
            const take: usize = @min(remaining, 8191);
            const word: u16 = (@as(u16, statuses[index]) << 13) | @as(u16, @intCast(take));
            try chunks.append(gpa, word);
            remaining -= take;
        }
        index += run;
    }
}

pub fn parseTwcc(gpa: std.mem.Allocator, packet: rtcp.Packet) Error!?Twcc {
    const feedback = parse(packet) orelse return null;
    if (feedback.kind != .twcc) return null;
    if (feedback.fci.len < 8) return error.Truncated;

    const fci = feedback.fci;
    const base_sequence = std.mem.readInt(u16, fci[0..2], .big);
    const status_count = std.mem.readInt(u16, fci[2..4], .big);
    const raw_reference: u32 = (@as(u32, fci[4]) << 16) |
        (@as(u32, fci[5]) << 8) |
        fci[6];
    const reference_time: i32 = if ((raw_reference & 0x80_0000) != 0)
        @as(i32, @intCast(raw_reference)) - 0x100_0000
    else
        @intCast(raw_reference);
    const feedback_packet_count = fci[7];

    const statuses = try gpa.alloc(u8, status_count);
    errdefer gpa.free(statuses);
    const deltas = try gpa.alloc(i32, status_count);
    errdefer gpa.free(deltas);
    @memset(deltas, 0);

    var offset: usize = 8;
    var produced: usize = 0;
    while (produced < statuses.len) {
        if (offset + 2 > fci.len) return error.Truncated;
        const chunk = std.mem.readInt(u16, fci[offset..][0..2], .big);
        offset += 2;

        if ((chunk & 0x8000) != 0) {
            if ((chunk & 0x4000) != 0) {
                var slot: usize = 0;
                while (slot < 7 and produced < statuses.len) : (slot += 1) {
                    const shift: u4 = @intCast(12 - 2 * slot);
                    statuses[produced] = @intCast((chunk >> shift) & 0x3);
                    produced += 1;
                }
            } else {
                var slot: usize = 0;
                while (slot < 14 and produced < statuses.len) : (slot += 1) {
                    const shift: u4 = @intCast(13 - slot);
                    statuses[produced] = @intCast((chunk >> shift) & 0x1);
                    produced += 1;
                }
            }
        } else {
            const symbol: u8 = @intCast((chunk >> 13) & 0x3);
            if (symbol > twcc_status.large_delta) return error.InvalidFeedback;
            const run: usize = @intCast(chunk & 0x1FFF);
            if (run == 0) return error.InvalidFeedback;
            var slot: usize = 0;
            while (slot < run and produced < statuses.len) : (slot += 1) {
                statuses[produced] = symbol;
                produced += 1;
            }
        }
    }

    for (statuses, 0..) |symbol, index| {
        switch (symbol) {
            twcc_status.not_received => {},
            twcc_status.small_delta => {
                if (offset + 1 > fci.len) return error.Truncated;
                deltas[index] = fci[offset];
                offset += 1;
            },
            twcc_status.large_delta => {
                if (offset + 2 > fci.len) return error.Truncated;
                deltas[index] = std.mem.readInt(i16, fci[offset..][0..2], .big);
                offset += 2;
            },
            else => return error.InvalidFeedback,
        }
    }

    return .{
        .base_sequence = base_sequence,
        .status_count = status_count,
        .reference_time = reference_time,
        .feedback_packet_count = feedback_packet_count,
        .statuses = statuses,
        .deltas = deltas,
    };
}

fn allBelow(values: []const u8, limit: u8) bool {
    for (values) |value| {
        if (value >= limit) return false;
    }
    return true;
}

fn allSame(values: []const u8) bool {
    if (values.len == 0) return true;
    for (values[1..]) |value| {
        if (value != values[0]) return false;
    }
    return true;
}

fn writeI24(dest: *[3]u8, value: i32) void {
    const raw: u32 = @bitCast(value);
    dest[0] = @truncate(raw >> 16);
    dest[1] = @truncate(raw >> 8);
    dest[2] = @truncate(raw);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "generic NACK packs losses into PID/BLP pairs" {
    const gpa = std.testing.allocator;
    const lost = [_]u16{ 100, 101, 103, 104, 118, 200 };
    const pairs = try packNack(gpa, &lost);
    defer gpa.free(pairs);

    // 100 covers 101/103/104 (BLP bits 0, 2, 3). 118 is 18 ahead, past the
    // 16-bit BLP window, so it starts a second pair; 200 starts a third.
    try std.testing.expectEqual(@as(usize, 3), pairs.len);
    try std.testing.expectEqual(@as(u16, 100), pairs[0].pid);
    try std.testing.expectEqual(@as(u16, 0x000D), pairs[0].blp);
    try std.testing.expectEqual(@as(u16, 118), pairs[1].pid);
    try std.testing.expectEqual(@as(u16, 200), pairs[2].pid);

    const expanded = try expandNack(gpa, pairs);
    defer gpa.free(expanded);
    try std.testing.expectEqualSlices(u16, &lost, expanded);
}

test "NACK packet round trips through the RTCP compound parser" {
    const gpa = std.testing.allocator;
    const lost = [_]u16{ 500, 501, 503 };
    const pairs = try packNack(gpa, &lost);
    defer gpa.free(pairs);

    const message = try buildNack(gpa, 0xdead_beef, 0x1122_3344, pairs);
    defer gpa.free(message);
    try std.testing.expectEqual(@as(usize, 16), message.len);
    try std.testing.expectEqual(@as(u8, 0x81), message[0]);
    try std.testing.expectEqual(@as(u8, 205), message[1]);

    const packets = try rtcp.parseCompound(gpa, message);
    defer rtcp.deinitPackets(gpa, packets);
    const feedback = parse(packets[0]).?;
    try std.testing.expectEqual(Kind.generic_nack, feedback.kind);
    try std.testing.expectEqual(@as(u32, 0xdead_beef), feedback.sender_ssrc);

    const parsed = try parseNack(gpa, packets[0]);
    defer gpa.free(parsed);
    try std.testing.expectEqualSlices(NackPair, pairs, parsed);
}

test "PLI is a bare feedback header" {
    const gpa = std.testing.allocator;
    const message = try buildPli(gpa, 0xaaaa_bbbb, 0xcccc_dddd);
    defer gpa.free(message);
    try std.testing.expectEqual(@as(usize, 12), message.len);

    const packets = try rtcp.parseCompound(gpa, message);
    defer rtcp.deinitPackets(gpa, packets);
    const feedback = parse(packets[0]).?;
    try std.testing.expectEqual(Kind.pli, feedback.kind);
    try std.testing.expectEqual(@as(u5, 1), feedback.format);
    try std.testing.expectEqual(@as(usize, 0), feedback.fci.len);
}

test "FIR lists target SSRCs in the FCI" {
    const gpa = std.testing.allocator;
    const entries = [_]FirEntry{
        .{ .ssrc = 0x1111_2222, .sequence = 7 },
        .{ .ssrc = 0x3333_4444, .sequence = 8 },
    };
    const message = try buildFir(gpa, 0xdead_beef, &entries);
    defer gpa.free(message);
    try std.testing.expectEqual(@as(usize, 28), message.len);

    const packets = try rtcp.parseCompound(gpa, message);
    defer rtcp.deinitPackets(gpa, packets);
    const feedback = parse(packets[0]).?;
    try std.testing.expectEqual(Kind.fir, feedback.kind);
    try std.testing.expectEqual(@as(u32, 0), feedback.media_ssrc);

    const parsed = try parseFir(gpa, packets[0]);
    defer gpa.free(parsed);
    try std.testing.expectEqualSlices(FirEntry, &entries, parsed);
}

test "REMB encodes an exponent and mantissa" {
    const gpa = std.testing.allocator;
    const ssrcs = [_]u32{ 0x1111_2222, 0x3333_4444 };
    const message = try buildRemb(gpa, 0xdead_beef, 1_200_000, &ssrcs);
    defer gpa.free(message);

    // 1,200,000 = 150,000 << 3, so exponent 3 and mantissa 150,000 (0x249F0).
    try std.testing.expectEqual(@as(usize, 28), message.len);
    try std.testing.expectEqualSlices(u8, "REMB", message[12..16]);
    try std.testing.expectEqual(@as(u8, 2), message[16]);
    try std.testing.expectEqual(@as(u8, 0x0E), message[17]);
    try std.testing.expectEqual(@as(u8, 0x49), message[18]);
    try std.testing.expectEqual(@as(u8, 0xF0), message[19]);

    const packets = try rtcp.parseCompound(gpa, message);
    defer rtcp.deinitPackets(gpa, packets);
    var remb = (try parseRemb(gpa, packets[0])).?;
    defer remb.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1_200_000), remb.bitrate_bps);
    try std.testing.expectEqual(@as(u6, 3), remb.exponent);
    try std.testing.expectEqual(@as(u32, 150_000), remb.mantissa);
    try std.testing.expectEqualSlices(u32, &ssrcs, remb.ssrcs);
}

test "REMB never reports less than the requested bitrate" {
    // 1,000,001 does not divide evenly by the exponent chosen for the mantissa.
    const encoded = encodeBitrate(1_000_001);
    const decoded = (@as(u64, encoded.mantissa) << encoded.exponent);
    try std.testing.expect(decoded >= 1_000_001);
    try std.testing.expect(decoded - 1_000_001 < (@as(u64, 1) << encoded.exponent));
}

test "TWCC uses status vectors for short mixed windows" {
    const gpa = std.testing.allocator;
    const statuses = [_]u8{
        twcc_status.not_received, twcc_status.small_delta,
        twcc_status.not_received, twcc_status.small_delta,
        twcc_status.not_received, twcc_status.small_delta,
        twcc_status.not_received, twcc_status.small_delta,
        twcc_status.not_received, twcc_status.small_delta,
        twcc_status.not_received, twcc_status.small_delta,
        twcc_status.not_received, twcc_status.small_delta,
    };
    const deltas = [_]i32{ 4, 4, 4, 4, 4, 4, 4 };

    const message = try buildTwcc(gpa, .{
        .sender_ssrc = 0xdead_beef,
        .base_sequence = 1000,
        .reference_time = 12_345,
        .feedback_packet_count = 9,
        .statuses = &statuses,
        .deltas = &deltas,
    });
    defer gpa.free(message);

    // One 1-bit status vector chunk: alternating 0/1, first symbol in bit 13.
    try std.testing.expectEqual(@as(u8, 0x95), message[20]);
    try std.testing.expectEqual(@as(u8, 0x55), message[21]);

    const packets = try rtcp.parseCompound(gpa, message);
    defer rtcp.deinitPackets(gpa, packets);
    var twcc = (try parseTwcc(gpa, packets[0])).?;
    defer twcc.deinit(gpa);

    try std.testing.expectEqual(@as(u16, 1000), twcc.base_sequence);
    try std.testing.expectEqual(@as(i32, 12_345), twcc.reference_time);
    try std.testing.expectEqual(@as(u8, 9), twcc.feedback_packet_count);
    try std.testing.expectEqualSlices(u8, &statuses, twcc.statuses);
    const expected = [_]i32{ 0, 4, 0, 4, 0, 4, 0, 4, 0, 4, 0, 4, 0, 4 };
    try std.testing.expectEqualSlices(i32, &expected, twcc.deltas);
}

test "TWCC rejects invalid status symbols and delta counts" {
    const gpa = std.testing.allocator;
    const invalid_status = [_]u8{3};
    const one_delta = [_]i32{1};
    try std.testing.expectError(error.InvalidFeedback, buildTwcc(gpa, .{
        .sender_ssrc = 1,
        .base_sequence = 0,
        .reference_time = 0,
        .feedback_packet_count = 0,
        .statuses = &invalid_status,
        .deltas = &one_delta,
    }));

    const received = [_]u8{ twcc_status.not_received, twcc_status.small_delta };
    const two_received = [_]u8{ twcc_status.small_delta, twcc_status.small_delta };
    try std.testing.expectError(error.InvalidLength, buildTwcc(gpa, .{
        .sender_ssrc = 1,
        .base_sequence = 0,
        .reference_time = 0,
        .feedback_packet_count = 0,
        .statuses = &two_received,
        .deltas = &one_delta,
    }));

    const too_many_deltas = [_]i32{ 1, 2 };
    try std.testing.expectError(error.InvalidLength, buildTwcc(gpa, .{
        .sender_ssrc = 1,
        .base_sequence = 0,
        .reference_time = 0,
        .feedback_packet_count = 0,
        .statuses = &received,
        .deltas = &too_many_deltas,
    }));
}

test "TWCC mixes run-length and two-bit vector chunks" {
    const gpa = std.testing.allocator;
    // 20 zeros (run length), 7 mixed low symbols (two-bit vector), then a
    // small delta that must use the 8-bit encoding.
    const statuses = [_]u8{
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        2, 0, 2, 0, 2, 0, 2, 1,
    };
    const deltas = [_]i32{ 400, 400, 400, 400, 8 };
    const message = try buildTwcc(gpa, .{
        .sender_ssrc = 1,
        .base_sequence = 0,
        .reference_time = -5,
        .feedback_packet_count = 0,
        .statuses = &statuses,
        .deltas = &deltas,
    });
    defer gpa.free(message);

    // First chunk: run of 20 "not received" => 0x0014.
    try std.testing.expectEqual(@as(u8, 0x00), message[20]);
    try std.testing.expectEqual(@as(u8, 0x14), message[21]);
    // Second chunk: two-bit vector 2,0,2,0,2,0,2 => 0xE222.
    try std.testing.expectEqual(@as(u8, 0xE2), message[22]);
    try std.testing.expectEqual(@as(u8, 0x22), message[23]);

    const packets = try rtcp.parseCompound(gpa, message);
    defer rtcp.deinitPackets(gpa, packets);
    var twcc = (try parseTwcc(gpa, packets[0])).?;
    defer twcc.deinit(gpa);

    try std.testing.expectEqualSlices(u8, &statuses, twcc.statuses);
    try std.testing.expectEqual(@as(i32, -5), twcc.reference_time);
    try std.testing.expectEqual(@as(i32, 400), twcc.deltas[20]);
    try std.testing.expectEqual(@as(i32, 8), twcc.deltas[27]);
    try std.testing.expectEqual(@as(?i64, 400), twcc.arrivalOffset(20));
    try std.testing.expectEqual(@as(?i64, 1600), twcc.arrivalOffset(26));
    try std.testing.expectEqual(@as(?i64, 1608), twcc.arrivalOffset(27));
    try std.testing.expect(twcc.arrivalOffset(0) == null);
}

test "feedback packets coexist in one compound packet" {
    const gpa = std.testing.allocator;
    const sr = try rtcp.buildSenderReport(gpa, .{ .sender_ssrc = 7 });
    defer gpa.free(sr);

    const lost = [_]u16{ 10, 11, 13 };
    const pairs = try packNack(gpa, &lost);
    defer gpa.free(pairs);
    const nack = try buildNack(gpa, 7, 42, pairs);
    defer gpa.free(nack);

    const pli = try buildPli(gpa, 7, 42);
    defer gpa.free(pli);

    const remb = try buildRemb(gpa, 7, 500_000, &.{42});
    defer gpa.free(remb);

    const statuses = [_]u8{ 1, 1, 0, 1 };
    const deltas = [_]i32{ 0, 4, 8 };
    const twcc = try buildTwcc(gpa, .{
        .sender_ssrc = 7,
        .base_sequence = 10,
        .reference_time = 0,
        .feedback_packet_count = 1,
        .statuses = &statuses,
        .deltas = &deltas,
    });
    defer gpa.free(twcc);

    const parts = [_][]const u8{ sr, nack, pli, remb, twcc };
    const compound = try rtcp.concatenate(gpa, &parts);
    defer gpa.free(compound);

    const packets = try rtcp.parseCompound(gpa, compound);
    defer rtcp.deinitPackets(gpa, packets);
    try std.testing.expectEqual(@as(usize, 5), packets.len);

    try std.testing.expectEqual(Kind.generic_nack, parse(packets[1]).?.kind);
    try std.testing.expectEqual(Kind.pli, parse(packets[2]).?.kind);
    try std.testing.expectEqual(Kind.remb, parse(packets[3]).?.kind);
    try std.testing.expectEqual(Kind.twcc, parse(packets[4]).?.kind);
}
