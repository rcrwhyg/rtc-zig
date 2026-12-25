//! SCTP over DTLS: packet and chunk codecs plus a DataChannel subset.
//!
//! Implemented (RFC 4960, RFC 8261, RFC 8832):
//!   - common header, CRC-32c checksum (Castagnoli)
//!   - chunk framing and padding
//!   - DATA, SACK, INIT/INIT-ACK, COOKIE ECHO/ACK, HEARTBEAT, SHUTDOWN
//!   - sender TSN/stream sequencing and fragmentation (B/E bits)
//!   - receiver reassembly, out-of-order queue, duplicate tracking and SACK
//!   - DCEP DATA_CHANNEL_OPEN/ACK and the WebRTC PPIDs
//!
//! Not implemented here: congestion control, retransmission timers, path MTU
//! and authentication chunks. The send-side runtime lives in
//! `sctp_runtime.zig`; stream reset (RFC 6525) and FORWARD-TSN codecs are
//! below. The ch8 project lesson layers its own congestion model on top.

const std = @import("std");

pub const Error = error{
    Truncated,
    InvalidChunk,
    InvalidChecksum,
    InvalidPacket,
    TooLarge,
} || std.mem.Allocator.Error;

pub const header_length: usize = 12;
pub const chunk_header_length: usize = 4;
pub const parameter_header_length: usize = 4;

/// WebRTC implementations conventionally use 5000 for both ports. RFC 8261
/// only requires the ports to demultiplex associations over one DTLS session.
pub const webrtc_port: u16 = 5000;

pub const ppid = struct {
    pub const dcep: u32 = 50;
    pub const webrtc_string: u32 = 51;
    pub const webrtc_binary_partial: u32 = 52; // deprecated
    pub const webrtc_binary: u32 = 53;
    pub const webrtc_string_partial: u32 = 54; // deprecated
    pub const webrtc_string_empty: u32 = 56;
    pub const webrtc_binary_empty: u32 = 57;
};

pub const chunk_type = struct {
    pub const data: u8 = 0;
    pub const init: u8 = 1;
    pub const init_ack: u8 = 2;
    pub const sack: u8 = 3;
    pub const heartbeat: u8 = 4;
    pub const heartbeat_ack: u8 = 5;
    pub const abort: u8 = 6;
    pub const shutdown: u8 = 7;
    pub const shutdown_ack: u8 = 8;
    pub const error_chunk: u8 = 9;
    pub const cookie_echo: u8 = 10;
    pub const cookie_ack: u8 = 11;
    pub const shutdown_complete: u8 = 14;
    /// RFC 4895.
    pub const auth: u8 = 15;
    pub const forward_tsn: u8 = 192;
    pub const reconfig: u8 = 130;
};

pub const data_flags = struct {
    pub const unordered: u8 = 0x04;
    pub const beginning: u8 = 0x02;
    pub const ending: u8 = 0x01;
};

pub const parameter_type = struct {
    pub const heartbeat_info: u16 = 1;
    pub const max_message_size: u16 = 4;
    pub const supported_extensions: u16 = 0x8008;
    pub const forward_tsn_supported: u16 = 0xC000;
};

// ---------------------------------------------------------------------------
// CRC-32c
// ---------------------------------------------------------------------------

const crc32c_table: [256]u32 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*entry, index| {
        var crc: u32 = @intCast(index);
        var bit: usize = 0;
        while (bit < 8) : (bit += 1) {
            crc = if ((crc & 1) != 0) (crc >> 1) ^ 0x82F6_3B78 else crc >> 1;
        }
        entry.* = crc;
    }
    break :blk table;
};

/// CRC-32c (Castagnoli) with the SCTP convention: the checksum field is
/// treated as zero while hashing. Public so a lesson can repair a packet after
/// deliberately corrupting a byte.
pub fn packetChecksum(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data, 0..) |byte, index| {
        const value: u8 = if (index >= 8 and index < 12) 0 else byte;
        crc = crc32c_table[@as(u8, @truncate(crc)) ^ value] ^ (crc >> 8);
    }
    return ~crc;
}

pub fn crc32c(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |byte| {
        crc = crc32c_table[@as(u8, @truncate(crc)) ^ byte] ^ (crc >> 8);
    }
    return ~crc;
}

// ---------------------------------------------------------------------------
// Packets and chunks
// ---------------------------------------------------------------------------

pub const Chunk = struct {
    kind: u8,
    flags: u8,
    /// Chunk value, without the four-byte header and without padding.
    value: []const u8,
};

pub const Packet = struct {
    source_port: u16,
    destination_port: u16,
    verification_tag: u32,
    chunks: []Chunk,

    pub fn deinit(self: *Packet, gpa: std.mem.Allocator) void {
        gpa.free(self.chunks);
        self.* = undefined;
    }
};

pub fn parsePacket(gpa: std.mem.Allocator, data: []const u8) Error!Packet {
    if (data.len < header_length) return error.Truncated;
    if (packetChecksum(data) != std.mem.readInt(u32, data[8..12], .big)) {
        return error.InvalidChecksum;
    }

    var chunks: std.ArrayList(Chunk) = .empty;
    errdefer chunks.deinit(gpa);

    var offset: usize = header_length;
    while (offset < data.len) {
        if (offset + chunk_header_length > data.len) return error.Truncated;
        const length = std.mem.readInt(u16, data[offset + 2 ..][0..2], .big);
        if (length < chunk_header_length) return error.InvalidChunk;
        if (offset + length > data.len) return error.Truncated;

        try chunks.append(gpa, .{
            .kind = data[offset],
            .flags = data[offset + 1],
            .value = data[offset + chunk_header_length ..][0 .. length - chunk_header_length],
        });

        const padded = (@as(usize, length) + 3) & ~@as(usize, 3);
        if (offset + padded > data.len) return error.Truncated;
        offset += padded;
    }

    return .{
        .source_port = std.mem.readInt(u16, data[0..2], .big),
        .destination_port = std.mem.readInt(u16, data[2..4], .big),
        .verification_tag = std.mem.readInt(u32, data[4..8], .big),
        .chunks = try chunks.toOwnedSlice(gpa),
    };
}

/// Serializes a packet from complete, already padded chunks.
pub fn buildPacket(
    gpa: std.mem.Allocator,
    source_port: u16,
    destination_port: u16,
    verification_tag: u32,
    chunks: []const []const u8,
) Error![]u8 {
    var total: usize = header_length;
    for (chunks) |chunk| total += chunk.len;

    const packet = try gpa.alloc(u8, total);
    errdefer gpa.free(packet);

    std.mem.writeInt(u16, packet[0..2], source_port, .big);
    std.mem.writeInt(u16, packet[2..4], destination_port, .big);
    std.mem.writeInt(u32, packet[4..8], verification_tag, .big);
    std.mem.writeInt(u32, packet[8..12], 0, .big);

    var offset: usize = header_length;
    for (chunks) |chunk| {
        @memcpy(packet[offset..][0..chunk.len], chunk);
        offset += chunk.len;
    }

    std.mem.writeInt(u32, packet[8..12], packetChecksum(packet), .big);
    return packet;
}

pub fn buildChunk(gpa: std.mem.Allocator, kind: u8, flags: u8, value: []const u8) Error![]u8 {
    const length = chunk_header_length + value.len;
    if (length > 0xFFFF) return error.TooLarge;
    const padded = (length + 3) & ~@as(usize, 3);

    const chunk = try gpa.alloc(u8, padded);
    @memset(chunk, 0);
    chunk[0] = kind;
    chunk[1] = flags;
    std.mem.writeInt(u16, chunk[2..4], @intCast(length), .big);
    @memcpy(chunk[chunk_header_length..][0..value.len], value);
    return chunk;
}

// ---------------------------------------------------------------------------
// DATA
// ---------------------------------------------------------------------------

pub const Data = struct {
    tsn: u32,
    stream_id: u16,
    stream_sequence: u16,
    ppid: u32,
    flags: u8,
    payload: []const u8,
};

pub fn buildDataChunk(
    gpa: std.mem.Allocator,
    flags: u8,
    tsn: u32,
    stream_id: u16,
    stream_sequence: u16,
    ppid_value: u32,
    payload: []const u8,
) Error![]u8 {
    const value = try gpa.alloc(u8, 12 + payload.len);
    defer gpa.free(value);

    std.mem.writeInt(u32, value[0..4], tsn, .big);
    std.mem.writeInt(u16, value[4..6], stream_id, .big);
    std.mem.writeInt(u16, value[6..8], stream_sequence, .big);
    std.mem.writeInt(u32, value[8..12], ppid_value, .big);
    @memcpy(value[12..][0..payload.len], payload);

    return buildChunk(gpa, chunk_type.data, flags, value);
}

pub fn parseData(chunk: Chunk) ?Data {
    if (chunk.kind != chunk_type.data or chunk.value.len < 12) return null;
    return .{
        .tsn = std.mem.readInt(u32, chunk.value[0..4], .big),
        .stream_id = std.mem.readInt(u16, chunk.value[4..6], .big),
        .stream_sequence = std.mem.readInt(u16, chunk.value[6..8], .big),
        .ppid = std.mem.readInt(u32, chunk.value[8..12], .big),
        .flags = chunk.flags,
        .payload = chunk.value[12..],
    };
}

// ---------------------------------------------------------------------------
// SACK
// ---------------------------------------------------------------------------

pub const GapBlock = struct {
    /// Offsets from the cumulative TSN ack, inclusive.
    start: u16,
    end: u16,
};

pub fn buildSackChunk(
    gpa: std.mem.Allocator,
    cumulative_tsn: u32,
    rwnd: u32,
    gaps: []const GapBlock,
    duplicates: []const u32,
) Error![]u8 {
    if (gaps.len > 0xFFFF or duplicates.len > 0xFFFF) return error.TooLarge;

    const value = try gpa.alloc(u8, 12 + gaps.len * 4 + duplicates.len * 4);
    defer gpa.free(value);

    std.mem.writeInt(u32, value[0..4], cumulative_tsn, .big);
    std.mem.writeInt(u32, value[4..8], rwnd, .big);
    std.mem.writeInt(u16, value[8..10], @intCast(gaps.len), .big);
    std.mem.writeInt(u16, value[10..12], @intCast(duplicates.len), .big);

    var offset: usize = 12;
    for (gaps) |gap| {
        std.mem.writeInt(u16, value[offset..][0..2], gap.start, .big);
        std.mem.writeInt(u16, value[offset + 2 ..][0..2], gap.end, .big);
        offset += 4;
    }
    for (duplicates) |tsn| {
        std.mem.writeInt(u32, value[offset..][0..4], tsn, .big);
        offset += 4;
    }

    return buildChunk(gpa, chunk_type.sack, 0, value);
}

pub const Sack = struct {
    cumulative_tsn: u32,
    rwnd: u32,
    gaps: []GapBlock,
    duplicates: []u32,

    pub fn deinit(self: *Sack, gpa: std.mem.Allocator) void {
        gpa.free(self.gaps);
        gpa.free(self.duplicates);
        self.* = undefined;
    }

    /// Whether `tsn` is acknowledged by this SACK.
    pub fn acknowledges(self: Sack, tsn: u32) bool {
        const distance = tsn -% (self.cumulative_tsn +% 1);
        if (distance >= 0x8000_0000) return true; // at or below the cumulative ack
        const offset = tsn -% self.cumulative_tsn;
        for (self.gaps) |gap| {
            if (offset >= gap.start and offset <= gap.end) return true;
        }
        return false;
    }
};

pub fn parseSack(gpa: std.mem.Allocator, chunk: Chunk) Error!Sack {
    if (chunk.kind != chunk_type.sack or chunk.value.len < 12) return error.InvalidChunk;

    const gap_count = std.mem.readInt(u16, chunk.value[8..10], .big);
    const duplicate_count = std.mem.readInt(u16, chunk.value[10..12], .big);
    if (chunk.value.len < 12 + @as(usize, gap_count) * 4 + @as(usize, duplicate_count) * 4) {
        return error.Truncated;
    }

    const gaps = try gpa.alloc(GapBlock, gap_count);
    errdefer gpa.free(gaps);
    var offset: usize = 12;
    for (gaps) |*gap| {
        gap.* = .{
            .start = std.mem.readInt(u16, chunk.value[offset..][0..2], .big),
            .end = std.mem.readInt(u16, chunk.value[offset + 2 ..][0..2], .big),
        };
        offset += 4;
    }

    const duplicates = try gpa.alloc(u32, duplicate_count);
    errdefer gpa.free(duplicates);
    for (duplicates) |*tsn| {
        tsn.* = std.mem.readInt(u32, chunk.value[offset..][0..4], .big);
        offset += 4;
    }

    return .{
        .cumulative_tsn = std.mem.readInt(u32, chunk.value[0..4], .big),
        .rwnd = std.mem.readInt(u32, chunk.value[4..8], .big),
        .gaps = gaps,
        .duplicates = duplicates,
    };
}

// ---------------------------------------------------------------------------
// Partial reliability: FORWARD-TSN (RFC 3758)
// ---------------------------------------------------------------------------

pub const SkippedStream = struct {
    stream_id: u16,
    stream_sequence: u16,
};

/// Builds a FORWARD-TSN chunk: the new cumulative TSN followed by the
/// (stream, SSN) pairs that were abandoned.
pub fn buildForwardTsnChunk(
    gpa: std.mem.Allocator,
    new_cumulative_tsn: u32,
    skipped: []const SkippedStream,
) Error![]u8 {
    const value = try gpa.alloc(u8, 4 + skipped.len * 4);
    defer gpa.free(value);
    std.mem.writeInt(u32, value[0..4], new_cumulative_tsn, .big);
    for (skipped, 0..) |entry, index| {
        const offset = 4 + index * 4;
        std.mem.writeInt(u16, value[offset..][0..2], entry.stream_id, .big);
        std.mem.writeInt(u16, value[offset + 2 ..][0..2], entry.stream_sequence, .big);
    }
    return buildChunk(gpa, chunk_type.forward_tsn, 0, value);
}

pub const ForwardTsn = struct {
    new_cumulative_tsn: u32,
    /// Allocated by `parseForwardTsn`.
    skipped: []SkippedStream,

    pub fn deinit(self: *ForwardTsn, gpa: std.mem.Allocator) void {
        gpa.free(self.skipped);
        self.* = undefined;
    }
};

pub fn parseForwardTsn(gpa: std.mem.Allocator, chunk: Chunk) Error!ForwardTsn {
    if (chunk.kind != chunk_type.forward_tsn) return error.InvalidChunk;
    if (chunk.value.len < 4 or (chunk.value.len - 4) % 4 != 0) return error.InvalidChunk;

    const count = (chunk.value.len - 4) / 4;
    const skipped = try gpa.alloc(SkippedStream, count);
    errdefer gpa.free(skipped);
    for (0..count) |index| {
        const offset = 4 + index * 4;
        skipped[index] = .{
            .stream_id = std.mem.readInt(u16, chunk.value[offset..][0..2], .big),
            .stream_sequence = std.mem.readInt(u16, chunk.value[offset + 2 ..][0..2], .big),
        };
    }

    return .{
        .new_cumulative_tsn = std.mem.readInt(u32, chunk.value[0..4], .big),
        .skipped = skipped,
    };
}

// ---------------------------------------------------------------------------
// Stream reconfiguration: RE-CONFIG (RFC 6525)
// ---------------------------------------------------------------------------

pub const reconfig = struct {
    pub const parameter = struct {
        pub const outgoing_reset: u16 = 13;
        pub const incoming_reset: u16 = 14;
        pub const ssn_tsn_reset: u16 = 15;
        pub const response: u16 = 16;
        pub const add_outgoing: u16 = 17;
        pub const add_incoming: u16 = 18;
    };

    /// Values of the 4-byte Result field.
    pub const result = struct {
        pub const nothing_to_do: u32 = 0;
        pub const performed: u32 = 1;
        pub const denied: u32 = 2;
        pub const wrong_ssn: u32 = 3;
        pub const request_in_progress: u32 = 4;
        pub const bad_sequence: u32 = 5;
        pub const in_progress: u32 = 6;
    };
};

fn buildReconfigChunk(
    gpa: std.mem.Allocator,
    parameter_kind: u16,
    value: []const u8,
) Error![]u8 {
    const parameter = try buildParameter(gpa, parameter_kind, value);
    defer gpa.free(parameter);
    return buildChunk(gpa, chunk_type.reconfig, 0, parameter);
}

/// Outgoing SSN Reset Request: length 16 + 2*N.
pub fn buildOutgoingResetChunk(
    gpa: std.mem.Allocator,
    request_sequence: u32,
    response_sequence: u32,
    last_tsn: u32,
    streams: []const u16,
) Error![]u8 {
    const value = try gpa.alloc(u8, 12 + streams.len * 2);
    defer gpa.free(value);
    std.mem.writeInt(u32, value[0..4], request_sequence, .big);
    std.mem.writeInt(u32, value[4..8], response_sequence, .big);
    std.mem.writeInt(u32, value[8..12], last_tsn, .big);
    for (streams, 0..) |stream_id, index| {
        std.mem.writeInt(u16, value[12 + index * 2 ..][0..2], stream_id, .big);
    }
    return buildReconfigChunk(gpa, reconfig.parameter.outgoing_reset, value);
}

/// Incoming SSN Reset Request: length 8 + 2*N.
pub fn buildIncomingResetChunk(
    gpa: std.mem.Allocator,
    request_sequence: u32,
    streams: []const u16,
) Error![]u8 {
    const value = try gpa.alloc(u8, 4 + streams.len * 2);
    defer gpa.free(value);
    std.mem.writeInt(u32, value[0..4], request_sequence, .big);
    for (streams, 0..) |stream_id, index| {
        std.mem.writeInt(u16, value[4 + index * 2 ..][0..2], stream_id, .big);
    }
    return buildReconfigChunk(gpa, reconfig.parameter.incoming_reset, value);
}

/// Re-configuration Response: length 12.
pub fn buildReconfigResponseChunk(
    gpa: std.mem.Allocator,
    response_sequence: u32,
    result: u32,
) Error![]u8 {
    var value: [8]u8 = undefined;
    std.mem.writeInt(u32, value[0..4], response_sequence, .big);
    std.mem.writeInt(u32, value[4..8], result, .big);
    return buildReconfigChunk(gpa, reconfig.parameter.response, &value);
}

/// RFC 6525 section 4.2: add outgoing or incoming streams.
pub fn buildAddStreamsChunk(
    gpa: std.mem.Allocator,
    request_sequence: u32,
    count: u16,
    incoming: bool,
) Error![]u8 {
    var value: [8]u8 = undefined;
    std.mem.writeInt(u32, value[0..4], request_sequence, .big);
    std.mem.writeInt(u16, value[4..6], count, .big);
    std.mem.writeInt(u16, value[6..8], 0, .big);
    const kind = if (incoming)
        reconfig.parameter.add_incoming
    else
        reconfig.parameter.add_outgoing;
    return buildReconfigChunk(gpa, kind, &value);
}

pub const AddStreams = struct {
    request_sequence: u32,
    count: u16,
    incoming: bool,
};

pub fn parseAddStreams(chunk: Chunk) Error!AddStreams {
    const parameter = try firstReconfigParameter(chunk);
    const incoming = switch (parameter.kind) {
        reconfig.parameter.add_outgoing => false,
        reconfig.parameter.add_incoming => true,
        else => return error.InvalidChunk,
    };
    if (parameter.value.len < 8) return error.InvalidChunk;
    return .{
        .request_sequence = std.mem.readInt(u32, parameter.value[0..4], .big),
        .count = std.mem.readInt(u16, parameter.value[4..6], .big),
        .incoming = incoming,
    };
}

const ReconfigParameter = struct {
    kind: u16,
    value: []const u8,
};

fn firstReconfigParameter(chunk: Chunk) Error!ReconfigParameter {
    if (chunk.kind != chunk_type.reconfig) return error.InvalidChunk;
    if (chunk.value.len < parameter_header_length) return error.InvalidChunk;
    const kind = std.mem.readInt(u16, chunk.value[0..2], .big);
    const length = std.mem.readInt(u16, chunk.value[2..4], .big);
    if (length < parameter_header_length or length > chunk.value.len) return error.InvalidChunk;
    return .{ .kind = kind, .value = chunk.value[parameter_header_length..length] };
}

pub const OutgoingReset = struct {
    request_sequence: u32,
    response_sequence: u32,
    last_tsn: u32,
    /// Allocated by `parseOutgoingReset`; empty means all streams.
    streams: []u16,

    pub fn deinit(self: *OutgoingReset, gpa: std.mem.Allocator) void {
        gpa.free(self.streams);
        self.* = undefined;
    }
};

pub fn parseOutgoingReset(gpa: std.mem.Allocator, chunk: Chunk) Error!OutgoingReset {
    const parameter = try firstReconfigParameter(chunk);
    if (parameter.kind != reconfig.parameter.outgoing_reset) return error.InvalidChunk;
    if (parameter.value.len < 12 or (parameter.value.len - 12) % 2 != 0) return error.InvalidChunk;

    const count = (parameter.value.len - 12) / 2;
    const streams = try gpa.alloc(u16, count);
    errdefer gpa.free(streams);
    for (streams, 0..) |*stream_id, index| {
        stream_id.* = std.mem.readInt(u16, parameter.value[12 + index * 2 ..][0..2], .big);
    }
    return .{
        .request_sequence = std.mem.readInt(u32, parameter.value[0..4], .big),
        .response_sequence = std.mem.readInt(u32, parameter.value[4..8], .big),
        .last_tsn = std.mem.readInt(u32, parameter.value[8..12], .big),
        .streams = streams,
    };
}

pub const IncomingReset = struct {
    request_sequence: u32,
    /// Allocated by `parseIncomingReset`; empty means all streams.
    streams: []u16,

    pub fn deinit(self: *IncomingReset, gpa: std.mem.Allocator) void {
        gpa.free(self.streams);
        self.* = undefined;
    }
};

pub fn parseIncomingReset(gpa: std.mem.Allocator, chunk: Chunk) Error!IncomingReset {
    const parameter = try firstReconfigParameter(chunk);
    if (parameter.kind != reconfig.parameter.incoming_reset) return error.InvalidChunk;
    if (parameter.value.len < 4 or (parameter.value.len - 4) % 2 != 0) return error.InvalidChunk;

    const count = (parameter.value.len - 4) / 2;
    const streams = try gpa.alloc(u16, count);
    errdefer gpa.free(streams);
    for (streams, 0..) |*stream_id, index| {
        stream_id.* = std.mem.readInt(u16, parameter.value[4 + index * 2 ..][0..2], .big);
    }
    return .{
        .request_sequence = std.mem.readInt(u32, parameter.value[0..4], .big),
        .streams = streams,
    };
}

pub const ReconfigResponse = struct {
    response_sequence: u32,
    result: u32,
};

pub fn parseReconfigResponse(chunk: Chunk) Error!ReconfigResponse {
    const parameter = try firstReconfigParameter(chunk);
    if (parameter.kind != reconfig.parameter.response or parameter.value.len < 8) {
        return error.InvalidChunk;
    }
    return .{
        .response_sequence = std.mem.readInt(u32, parameter.value[0..4], .big),
        .result = std.mem.readInt(u32, parameter.value[4..8], .big),
    };
}

// ---------------------------------------------------------------------------
// INIT, COOKIE, HEARTBEAT, SHUTDOWN
// ---------------------------------------------------------------------------

pub const Parameter = struct {
    kind: u16,
    value: []const u8,
};

pub const ParameterInput = struct {
    kind: u16,
    value: []const u8,
};

pub const Init = struct {
    initiate_tag: u32,
    rwnd: u32,
    outbound_streams: u16,
    inbound_streams: u16,
    initial_tsn: u32,
    parameters: []Parameter,

    pub fn deinit(self: *Init, gpa: std.mem.Allocator) void {
        gpa.free(self.parameters);
        self.* = undefined;
    }
};

pub fn buildParameter(gpa: std.mem.Allocator, kind: u16, value: []const u8) Error![]u8 {
    const length = parameter_header_length + value.len;
    if (length > 0xFFFF) return error.TooLarge;
    const padded = (length + 3) & ~@as(usize, 3);

    const parameter = try gpa.alloc(u8, padded);
    @memset(parameter, 0);
    std.mem.writeInt(u16, parameter[0..2], kind, .big);
    std.mem.writeInt(u16, parameter[2..4], @intCast(length), .big);
    @memcpy(parameter[parameter_header_length..][0..value.len], value);
    return parameter;
}

pub fn buildInitChunk(
    gpa: std.mem.Allocator,
    kind: u8,
    initiate_tag: u32,
    rwnd: u32,
    outbound_streams: u16,
    inbound_streams: u16,
    initial_tsn: u32,
    parameters: []const ParameterInput,
) Error![]u8 {
    var value_length: usize = 16;
    for (parameters) |parameter| {
        value_length += (parameter_header_length + parameter.value.len + 3) & ~@as(usize, 3);
    }

    const value = try gpa.alloc(u8, value_length);
    defer gpa.free(value);

    std.mem.writeInt(u32, value[0..4], initiate_tag, .big);
    std.mem.writeInt(u32, value[4..8], rwnd, .big);
    std.mem.writeInt(u16, value[8..10], outbound_streams, .big);
    std.mem.writeInt(u16, value[10..12], inbound_streams, .big);
    std.mem.writeInt(u32, value[12..16], initial_tsn, .big);

    var offset: usize = 16;
    for (parameters) |parameter| {
        const encoded = try buildParameter(gpa, parameter.kind, parameter.value);
        defer gpa.free(encoded);
        @memcpy(value[offset..][0..encoded.len], encoded);
        offset += encoded.len;
    }

    return buildChunk(gpa, kind, 0, value);
}

pub fn parseInit(gpa: std.mem.Allocator, chunk: Chunk) Error!Init {
    if ((chunk.kind != chunk_type.init and chunk.kind != chunk_type.init_ack) or chunk.value.len < 16) {
        return error.InvalidChunk;
    }

    var parameters: std.ArrayList(Parameter) = .empty;
    errdefer parameters.deinit(gpa);

    var offset: usize = 16;
    while (offset < chunk.value.len) {
        if (offset + 4 > chunk.value.len) return error.Truncated;
        const kind = std.mem.readInt(u16, chunk.value[offset..][0..2], .big);
        const length = std.mem.readInt(u16, chunk.value[offset + 2 ..][0..2], .big);
        if (length < 4 or offset + length > chunk.value.len) return error.Truncated;
        try parameters.append(gpa, .{ .kind = kind, .value = chunk.value[offset + 4 ..][0 .. length - 4] });
        offset += (@as(usize, length) + 3) & ~@as(usize, 3);
    }

    return .{
        .initiate_tag = std.mem.readInt(u32, chunk.value[0..4], .big),
        .rwnd = std.mem.readInt(u32, chunk.value[4..8], .big),
        .outbound_streams = std.mem.readInt(u16, chunk.value[8..10], .big),
        .inbound_streams = std.mem.readInt(u16, chunk.value[10..12], .big),
        .initial_tsn = std.mem.readInt(u32, chunk.value[12..16], .big),
        .parameters = try parameters.toOwnedSlice(gpa),
    };
}

pub fn buildCookieEcho(gpa: std.mem.Allocator, cookie: []const u8) Error![]u8 {
    return buildChunk(gpa, chunk_type.cookie_echo, 0, cookie);
}

pub fn buildCookieAck(gpa: std.mem.Allocator) Error![]u8 {
    return buildChunk(gpa, chunk_type.cookie_ack, 0, &.{});
}

pub fn buildHeartbeat(gpa: std.mem.Allocator, info: []const u8) Error![]u8 {
    const parameter = try buildParameter(gpa, parameter_type.heartbeat_info, info);
    defer gpa.free(parameter);
    return buildChunk(gpa, chunk_type.heartbeat, 0, parameter);
}

/// RFC 4960 section 8.3: the acknowledgement copies the Heartbeat Info
/// parameter verbatim, so the chunk value is the original parameter bytes.
pub fn buildHeartbeatAck(gpa: std.mem.Allocator, info: []const u8) Error![]u8 {
    const parameter = try buildParameter(gpa, parameter_type.heartbeat_info, info);
    defer gpa.free(parameter);
    return buildChunk(gpa, chunk_type.heartbeat_ack, 0, parameter);
}

pub fn parseHeartbeatInfo(chunk: Chunk) Error![]const u8 {
    if (chunk.kind != chunk_type.heartbeat and chunk.kind != chunk_type.heartbeat_ack) {
        return error.InvalidChunk;
    }
    if (chunk.value.len < parameter_header_length) return error.InvalidChunk;
    const kind = std.mem.readInt(u16, chunk.value[0..2], .big);
    const length = std.mem.readInt(u16, chunk.value[2..4], .big);
    if (kind != parameter_type.heartbeat_info) return error.InvalidChunk;
    if (length < parameter_header_length or length > chunk.value.len) return error.InvalidChunk;
    return chunk.value[parameter_header_length..length];
}

// ---------------------------------------------------------------------------
// AUTH (RFC 4895)
// ---------------------------------------------------------------------------

pub const auth = struct {
    /// AUTH chunk value: Shared Key Identifier, HMAC Identifier, HMAC.
    pub const header_length: usize = 4;

    pub const hmac = struct {
        pub const none: u16 = 0;
        pub const sha1: u16 = 1;
        pub const sha256: u16 = 2;

        pub fn length(id: u16) ?usize {
            return switch (id) {
                sha1 => 20,
                sha256 => 32,
                else => null,
            };
        }
    };
};

pub const AuthStatus = enum {
    ok,
    missing,
    unknown_key,
    bad_hmac,
    unsupported,
    invalid,
};

pub const AuthKey = struct {
    id: u16,
    /// Borrowed; the caller keeps the bytes alive.
    bytes: []const u8,
};

pub const Keyring = struct {
    gpa: std.mem.Allocator,
    keys: std.ArrayList(AuthKey),

    pub fn init(gpa: std.mem.Allocator) Keyring {
        return .{ .gpa = gpa, .keys = .empty };
    }

    pub fn deinit(self: *Keyring) void {
        self.keys.deinit(self.gpa);
        self.* = undefined;
    }

    /// Installs or replaces a key. Only the key list is owned; `bytes` must
    /// outlive the keyring.
    pub fn put(self: *Keyring, key: AuthKey) !void {
        for (self.keys.items) |*existing| {
            if (existing.id == key.id) {
                existing.* = key;
                return;
            }
        }
        try self.keys.append(self.gpa, key);
    }

    pub fn remove(self: *Keyring, id: u16) bool {
        for (self.keys.items, 0..) |key, index| {
            if (key.id != id) continue;
            _ = self.keys.swapRemove(index);
            return true;
        }
        return false;
    }

    pub fn get(self: *const Keyring, id: u16) ?AuthKey {
        for (self.keys.items) |key| {
            if (key.id == id) return key;
        }
        return null;
    }
};

pub const AuthOptions = struct {
    key_id: u16,
    algorithm: u16 = auth.hmac.sha1,
    key: []const u8,
};

fn computeHmac(algorithm: u16, key: []const u8, message: []const u8, out: []u8) Error!void {
    switch (algorithm) {
        auth.hmac.sha1 => {
            if (out.len < 20) return error.InvalidChunk;
            var mac: [20]u8 = undefined;
            std.crypto.auth.hmac.HmacSha1.create(&mac, message, key);
            @memcpy(out[0..20], &mac);
        },
        auth.hmac.sha256 => {
            if (out.len < 32) return error.InvalidChunk;
            var mac: [32]u8 = undefined;
            std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, message, key);
            @memcpy(out[0..32], &mac);
        },
        else => return error.InvalidChunk,
    }
}

/// Appends an AUTH chunk and signs the whole packet. The HMAC is computed with
/// both the packet checksum and the AUTH HMAC field set to zero, per RFC 4895
/// section 4.2; the checksum is then filled in.
pub fn buildAuthenticatedPacket(
    gpa: std.mem.Allocator,
    source_port: u16,
    destination_port: u16,
    verification_tag: u32,
    chunks: []const []const u8,
    options: AuthOptions,
) Error![]u8 {
    const hmac_length = auth.hmac.length(options.algorithm) orelse return error.InvalidChunk;

    var value: [auth.header_length + 32]u8 = @splat(0);
    std.mem.writeInt(u16, value[0..2], options.key_id, .big);
    std.mem.writeInt(u16, value[2..4], options.algorithm, .big);

    const auth_chunk = try buildChunk(gpa, chunk_type.auth, 0, value[0 .. auth.header_length + hmac_length]);
    defer gpa.free(auth_chunk);

    const all = try gpa.alloc([]const u8, chunks.len + 1);
    defer gpa.free(all);
    @memcpy(all[0..chunks.len], chunks);
    all[chunks.len] = auth_chunk;

    const packet = try buildPacket(gpa, source_port, destination_port, verification_tag, all);
    errdefer gpa.free(packet);

    var auth_offset: usize = header_length;
    for (chunks) |chunk| auth_offset += chunk.len;

    var digest: [32]u8 = undefined;
    std.mem.writeInt(u32, packet[8..12], 0, .big);
    try computeHmac(options.algorithm, options.key, packet, digest[0..hmac_length]);

    const hmac_at = auth_offset + chunk_header_length + auth.header_length;
    @memcpy(packet[hmac_at..][0..hmac_length], digest[0..hmac_length]);
    std.mem.writeInt(u32, packet[8..12], packetChecksum(packet), .big);
    return packet;
}

/// Locates the AUTH chunk, looks up its shared key and recomputes the HMAC over
/// a copy with the checksum and HMAC fields zeroed. The packet checksum itself
/// is not required to be valid first, so an attacker who fixes the CRC after
/// tampering is still caught by the HMAC.
pub fn verifyAuth(gpa: std.mem.Allocator, data: []const u8, keyring: *const Keyring) AuthStatus {
    if (data.len < header_length) return .invalid;

    var offset: usize = header_length;
    var auth_offset: ?usize = null;
    var auth_value: []const u8 = &.{};
    while (offset < data.len) {
        if (offset + chunk_header_length > data.len) return .invalid;
        const length = std.mem.readInt(u16, data[offset + 2 ..][0..2], .big);
        if (length < chunk_header_length) return .invalid;
        if (offset + length > data.len) return .invalid;
        if (data[offset] == chunk_type.auth and auth_offset == null) {
            auth_offset = offset;
            auth_value = data[offset + chunk_header_length ..][0 .. length - chunk_header_length];
        }
        const padded = (@as(usize, length) + 3) & ~@as(usize, 3);
        if (offset + padded > data.len) return .invalid;
        offset += padded;
    }

    const auth_at = auth_offset orelse return .missing;
    if (auth_value.len < auth.header_length) return .invalid;
    const key_id = std.mem.readInt(u16, auth_value[0..2], .big);
    const algorithm = std.mem.readInt(u16, auth_value[2..4], .big);
    const hmac_length = auth.hmac.length(algorithm) orelse return .unsupported;
    if (auth_value.len < auth.header_length + hmac_length) return .invalid;

    const key = keyring.get(key_id) orelse return .unknown_key;

    const copy = gpa.dupe(u8, data) catch return .invalid;
    defer gpa.free(copy);
    std.mem.writeInt(u32, copy[8..12], 0, .big);
    const hmac_at = auth_at + chunk_header_length + auth.header_length;
    @memset(copy[hmac_at..][0..hmac_length], 0);

    var expected: [32]u8 = undefined;
    computeHmac(algorithm, key.bytes, copy, expected[0..hmac_length]) catch return .invalid;

    var difference: u8 = 0;
    for (auth_value[auth.header_length..][0..hmac_length], expected[0..hmac_length]) |provided, computed| {
        difference |= provided ^ computed;
    }
    return if (difference == 0) .ok else .bad_hmac;
}

pub fn buildShutdown(gpa: std.mem.Allocator, cumulative_tsn: u32) Error![]u8 {
    var value: [4]u8 = undefined;
    std.mem.writeInt(u32, &value, cumulative_tsn, .big);
    return buildChunk(gpa, chunk_type.shutdown, 0, &value);
}

pub fn buildShutdownAck(gpa: std.mem.Allocator) Error![]u8 {
    return buildChunk(gpa, chunk_type.shutdown_ack, 0, &.{});
}

pub fn buildShutdownComplete(gpa: std.mem.Allocator) Error![]u8 {
    return buildChunk(gpa, chunk_type.shutdown_complete, 0, &.{});
}

// ---------------------------------------------------------------------------
// Sender
// ---------------------------------------------------------------------------

const StreamState = struct {
    id: u16,
    next_sequence: u16,
};

pub const SentChunk = struct {
    tsn: u32,
    /// Complete padded chunk, owned by the sender.
    bytes: []u8,
};

pub const Sender = struct {
    gpa: std.mem.Allocator,
    next_tsn: u32,
    streams: std.ArrayList(StreamState),
    inflight: std.ArrayList(SentChunk),

    pub fn init(gpa: std.mem.Allocator, initial_tsn: u32) Sender {
        return .{
            .gpa = gpa,
            .next_tsn = initial_tsn,
            .streams = .empty,
            .inflight = .empty,
        };
    }

    pub fn deinit(self: *Sender) void {
        for (self.inflight.items) |entry| self.gpa.free(entry.bytes);
        self.inflight.deinit(self.gpa);
        self.streams.deinit(self.gpa);
        self.* = undefined;
    }

    fn sequenceFor(self: *Sender, stream_id: u16) Error!u16 {
        for (self.streams.items) |*stream| {
            if (stream.id == stream_id) {
                const sequence = stream.next_sequence;
                stream.next_sequence +%= 1;
                return sequence;
            }
        }
        try self.streams.append(self.gpa, .{ .id = stream_id, .next_sequence = 1 });
        return 0;
    }

    /// Fragments one user message into DATA chunks and returns them
    /// concatenated, ready to be bundled into a packet. Each chunk is also
    /// retained for retransmission.
    pub fn send(
        self: *Sender,
        stream_id: u16,
        unordered: bool,
        ppid_value: u32,
        payload: []const u8,
        max_chunk_payload: usize,
    ) Error![]u8 {
        if (payload.len == 0 or max_chunk_payload == 0) return error.InvalidChunk;

        const sequence = if (unordered) 0 else try self.sequenceFor(stream_id);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);

        var offset: usize = 0;
        while (offset < payload.len) {
            const take = @min(max_chunk_payload, payload.len - offset);
            var flags: u8 = 0;
            if (unordered) flags |= data_flags.unordered;
            if (offset == 0) flags |= data_flags.beginning;
            if (offset + take == payload.len) flags |= data_flags.ending;

            const tsn = self.next_tsn;
            self.next_tsn +%= 1;

            const chunk = try buildDataChunk(
                self.gpa,
                flags,
                tsn,
                stream_id,
                sequence,
                ppid_value,
                payload[offset..][0..take],
            );
            try self.inflight.append(self.gpa, .{ .tsn = tsn, .bytes = chunk });
            try out.appendSlice(self.gpa, chunk);
            offset += take;
        }

        return out.toOwnedSlice(self.gpa);
    }

    /// Drops acknowledged chunks. Returns how many were removed.
    pub fn acknowledge(self: *Sender, sack: Sack) usize {
        var removed: usize = 0;
        var kept: usize = 0;
        for (self.inflight.items) |entry| {
            if (sack.acknowledges(entry.tsn)) {
                self.gpa.free(entry.bytes);
                removed += 1;
            } else {
                self.inflight.items[kept] = entry;
                kept += 1;
            }
        }
        self.inflight.shrinkRetainingCapacity(kept);
        return removed;
    }

    /// Concatenates everything still in flight, for a retransmission packet.
    pub fn retransmit(self: *Sender) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        for (self.inflight.items) |entry| try out.appendSlice(self.gpa, entry.bytes);
        return out.toOwnedSlice(self.gpa);
    }
};

// ---------------------------------------------------------------------------
// Receiver
// ---------------------------------------------------------------------------

pub const Message = struct {
    stream_id: u16,
    stream_sequence: u16,
    ppid: u32,
    unordered: bool,
    payload: []u8,

    pub fn deinit(self: *Message, gpa: std.mem.Allocator) void {
        gpa.free(self.payload);
        self.* = undefined;
    }
};

const Pending = struct {
    data: Data,
    stored: []u8,
};

pub const Receiver = struct {
    gpa: std.mem.Allocator,
    next_expected_tsn: u32,
    pending: std.ArrayList(Pending),
    duplicates: std.ArrayList(u32),
    reassembly: std.ArrayList(u8),
    reassembly_active: bool = false,
    reassembly_stream: u16 = 0,
    reassembly_sequence: u16 = 0,
    reassembly_ppid: u32 = 0,
    reassembly_unordered: bool = false,
    /// Messages abandoned by a FORWARD-TSN; dropped when they complete.
    abandoned: std.ArrayList(SkippedStream),
    forwarded: usize = 0,

    pub fn init(gpa: std.mem.Allocator, initial_tsn: u32) Receiver {
        return .{
            .gpa = gpa,
            .next_expected_tsn = initial_tsn,
            .pending = .empty,
            .duplicates = .empty,
            .reassembly = .empty,
            .abandoned = .empty,
        };
    }

    pub fn deinit(self: *Receiver) void {
        for (self.pending.items) |entry| self.gpa.free(entry.stored);
        self.pending.deinit(self.gpa);
        self.duplicates.deinit(self.gpa);
        self.reassembly.deinit(self.gpa);
        self.abandoned.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn cumulativeTsn(self: *const Receiver) u32 {
        return self.next_expected_tsn -% 1;
    }

    /// Processes one DATA chunk. Completed messages are appended to
    /// `messages`; the caller owns and must deinit them.
    pub fn receive(
        self: *Receiver,
        chunk: Chunk,
        messages: *std.ArrayList(Message),
    ) Error!void {
        const data = parseData(chunk) orelse return error.InvalidChunk;
        const distance = data.tsn -% self.next_expected_tsn;

        if (distance == 0) {
            try self.deliver(data, messages);
            self.next_expected_tsn +%= 1;
            try self.drainPending(messages);
            return;
        }

        if (distance >= 0x8000_0000) {
            try self.duplicates.append(self.gpa, data.tsn);
            return;
        }

        for (self.pending.items) |entry| {
            if (entry.data.tsn == data.tsn) {
                try self.duplicates.append(self.gpa, data.tsn);
                return;
            }
        }

        const stored = try self.gpa.dupe(u8, data.payload);
        try self.pending.append(self.gpa, .{
            .data = .{
                .tsn = data.tsn,
                .stream_id = data.stream_id,
                .stream_sequence = data.stream_sequence,
                .ppid = data.ppid,
                .flags = data.flags,
                .payload = stored,
            },
            .stored = stored,
        });
    }

    /// Applies a FORWARD-TSN: the new cumulative TSN skips everything up to
    /// and including it, and the listed stream/SSN pairs are abandoned. Any
    /// contiguous data that becomes deliverable is appended to `messages`.
    pub fn forwardTsn(
        self: *Receiver,
        new_cumulative_tsn: u32,
        skipped: []const SkippedStream,
        messages: *std.ArrayList(Message),
    ) Error!void {
        self.next_expected_tsn = new_cumulative_tsn +% 1;

        var index: usize = 0;
        while (index < self.pending.items.len) {
            const distance = new_cumulative_tsn -% self.pending.items[index].data.tsn;
            if (distance < 0x8000_0000) {
                self.gpa.free(self.pending.items[index].stored);
                _ = self.pending.swapRemove(index);
                continue;
            }
            index += 1;
        }

        for (skipped) |entry| {
            var duplicate = false;
            for (self.abandoned.items) |existing| {
                if (existing.stream_id == entry.stream_id and
                    existing.stream_sequence == entry.stream_sequence)
                {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) try self.abandoned.append(self.gpa, entry);
        }

        self.forwarded += 1;
        try self.drainPending(messages);
    }

    fn takeAbandoned(self: *Receiver, stream_id: u16, sequence: u16) bool {
        for (self.abandoned.items, 0..) |entry, index| {
            if (entry.stream_id == stream_id and entry.stream_sequence == sequence) {
                _ = self.abandoned.orderedRemove(index);
                return true;
            }
        }
        return false;
    }

    fn drainPending(self: *Receiver, messages: *std.ArrayList(Message)) Error!void {
        while (true) {
            var found: ?usize = null;
            for (self.pending.items, 0..) |entry, index| {
                if (entry.data.tsn == self.next_expected_tsn) {
                    found = index;
                    break;
                }
            }
            const index = found orelse return;
            const entry = self.pending.items[index];
            try self.deliver(entry.data, messages);
            self.gpa.free(entry.stored);
            _ = self.pending.orderedRemove(index);
            self.next_expected_tsn +%= 1;
        }
    }

    fn deliver(self: *Receiver, data: Data, messages: *std.ArrayList(Message)) Error!void {
        const beginning = (data.flags & data_flags.beginning) != 0;
        const ending = (data.flags & data_flags.ending) != 0;
        const unordered = (data.flags & data_flags.unordered) != 0;

        if (beginning) {
            if (self.reassembly_active) self.reassembly.clearRetainingCapacity();
            self.reassembly_active = true;
            self.reassembly_stream = data.stream_id;
            self.reassembly_sequence = data.stream_sequence;
            self.reassembly_ppid = data.ppid;
            self.reassembly_unordered = unordered;
        } else if (!self.reassembly_active) {
            return;
        }

        try self.reassembly.appendSlice(self.gpa, data.payload);
        if (!ending) return;

        if (self.takeAbandoned(self.reassembly_stream, self.reassembly_sequence)) {
            self.reassembly.clearRetainingCapacity();
            self.reassembly_active = false;
            return;
        }

        const payload = try self.gpa.dupe(u8, self.reassembly.items);
        errdefer self.gpa.free(payload);
        try messages.append(self.gpa, .{
            .stream_id = self.reassembly_stream,
            .stream_sequence = self.reassembly_sequence,
            .ppid = self.reassembly_ppid,
            .unordered = self.reassembly_unordered,
            .payload = payload,
        });
        self.reassembly.clearRetainingCapacity();
        self.reassembly_active = false;
    }

    /// Builds a SACK with gap ack blocks relative to the cumulative TSN.
    pub fn buildSack(self: *Receiver, rwnd: u32) Error![]u8 {
        var offsets: std.ArrayList(u16) = .empty;
        defer offsets.deinit(self.gpa);

        for (self.pending.items) |entry| {
            const offset = entry.data.tsn -% self.cumulativeTsn();
            if (offset == 0 or offset > 0xFFFF) continue;
            try offsets.append(self.gpa, @intCast(offset));
        }
        std.sort.pdq(u16, offsets.items, {}, std.sort.asc(u16));

        var gaps: std.ArrayList(GapBlock) = .empty;
        defer gaps.deinit(self.gpa);
        for (offsets.items) |offset| {
            if (gaps.items.len > 0 and gaps.items[gaps.items.len - 1].end + 1 == offset) {
                gaps.items[gaps.items.len - 1].end = offset;
            } else {
                try gaps.append(self.gpa, .{ .start = offset, .end = offset });
            }
        }

        const chunk = try buildSackChunk(
            self.gpa,
            self.cumulativeTsn(),
            rwnd,
            gaps.items,
            self.duplicates.items,
        );
        self.duplicates.clearRetainingCapacity();
        return chunk;
    }
};

// ---------------------------------------------------------------------------
// DCEP (RFC 8832)
// ---------------------------------------------------------------------------

pub const dcep = struct {
    pub const open_message: u8 = 0x03;
    pub const ack_message: u8 = 0x02;

    pub const channel_type = struct {
        pub const reliable: u8 = 0x00;
        pub const reliable_unordered: u8 = 0x80;
        pub const partial_rexmit: u8 = 0x01;
        pub const partial_timed: u8 = 0x02;
        pub const partial_rexmit_unordered: u8 = 0x81;
        pub const partial_timed_unordered: u8 = 0x82;
    };

    pub const Open = struct {
        channel_type: u8,
        priority: u16,
        reliability: u32,
        /// Borrowed from the message buffer.
        label: []const u8,
        /// Borrowed from the message buffer.
        protocol: []const u8,
    };

    pub fn buildOpen(
        gpa: std.mem.Allocator,
        channel: u8,
        priority: u16,
        reliability: u32,
        label: []const u8,
        protocol: []const u8,
    ) Error![]u8 {
        if (label.len > 0xFFFF or protocol.len > 0xFFFF) return error.TooLarge;

        const message = try gpa.alloc(u8, 12 + label.len + protocol.len);
        message[0] = open_message;
        message[1] = channel;
        std.mem.writeInt(u16, message[2..4], priority, .big);
        std.mem.writeInt(u32, message[4..8], reliability, .big);
        std.mem.writeInt(u16, message[8..10], @intCast(label.len), .big);
        std.mem.writeInt(u16, message[10..12], @intCast(protocol.len), .big);
        @memcpy(message[12..][0..label.len], label);
        @memcpy(message[12 + label.len ..][0..protocol.len], protocol);
        return message;
    }

    pub fn parseOpen(data: []const u8) ?Open {
        if (data.len < 12 or data[0] != open_message) return null;
        const label_length = std.mem.readInt(u16, data[8..10], .big);
        const protocol_length = std.mem.readInt(u16, data[10..12], .big);
        if (data.len < 12 + @as(usize, label_length) + @as(usize, protocol_length)) return null;
        return .{
            .channel_type = data[1],
            .priority = std.mem.readInt(u16, data[2..4], .big),
            .reliability = std.mem.readInt(u32, data[4..8], .big),
            .label = data[12..][0..label_length],
            .protocol = data[12 + label_length ..][0..protocol_length],
        };
    }

    pub fn buildAck(gpa: std.mem.Allocator) Error![]u8 {
        const message = try gpa.alloc(u8, 1);
        message[0] = ack_message;
        return message;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "CRC-32c matches the standard check value" {
    try std.testing.expectEqual(@as(u32, 0xE306_9283), crc32c("123456789"));
}

fn chunkView(bytes: []const u8) Chunk {
    const length = std.mem.readInt(u16, bytes[2..4], .big);
    return .{
        .kind = bytes[0],
        .flags = bytes[1],
        .value = bytes[4..][0 .. length - chunk_header_length],
    };
}

test "packet round trips and rejects a corrupted checksum" {
    const gpa = std.testing.allocator;
    const data_chunk = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 77, 0, 0, ppid.webrtc_string, "hello");
    defer gpa.free(data_chunk);

    const parts = [_][]const u8{data_chunk};
    const packet = try buildPacket(gpa, webrtc_port, webrtc_port, 0x1122_3344, &parts);
    defer gpa.free(packet);

    // Cross-checked with tools/sctp_vectors.py.
    try std.testing.expectEqual(@as(u32, 0x8404_668F), std.mem.readInt(u32, packet[8..12], .big));

    var parsed = try parsePacket(gpa, packet);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(@as(u16, webrtc_port), parsed.source_port);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), parsed.verification_tag);
    try std.testing.expectEqual(@as(usize, 1), parsed.chunks.len);

    const data = parseData(parsed.chunks[0]).?;
    try std.testing.expectEqual(@as(u32, 77), data.tsn);
    try std.testing.expectEqualStrings("hello", data.payload);

    const corrupted = try gpa.dupe(u8, packet);
    defer gpa.free(corrupted);
    corrupted[corrupted.len - 1] ^= 0x01;
    try std.testing.expectError(error.InvalidChecksum, parsePacket(gpa, corrupted));
}

test "SACK gap blocks are relative to the cumulative TSN" {
    const gpa = std.testing.allocator;
    const gaps = [_]GapBlock{ .{ .start = 2, .end = 3 }, .{ .start = 5, .end = 5 } };
    const duplicates = [_]u32{40};
    const chunk = try buildSackChunk(gpa, 100, 65535, &gaps, &duplicates);
    defer gpa.free(chunk);

    var sack = try parseSack(gpa, .{ .kind = chunk_type.sack, .flags = 0, .value = chunk[4..] });
    defer sack.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 100), sack.cumulative_tsn);
    try std.testing.expectEqual(@as(u32, 65535), sack.rwnd);
    try std.testing.expectEqualSlices(GapBlock, &gaps, sack.gaps);
    try std.testing.expectEqualSlices(u32, &duplicates, sack.duplicates);

    try std.testing.expect(sack.acknowledges(100));
    try std.testing.expect(sack.acknowledges(102));
    try std.testing.expect(sack.acknowledges(103));
    try std.testing.expect(!sack.acknowledges(104));
    try std.testing.expect(sack.acknowledges(105));
    try std.testing.expect(!sack.acknowledges(106));
}

test "sender fragments messages and retransmits unacknowledged chunks" {
    const gpa = std.testing.allocator;
    var sender = Sender.init(gpa, 1000);
    defer sender.deinit();

    const payload = "abcdefghijklmnopqrstuvwxyz"; // 26 bytes, 10 per chunk
    const chunks = try sender.send(3, false, ppid.webrtc_string, payload, 10);
    defer gpa.free(chunks);

    // Three chunks, each 4 + 12 + payload padded.
    try std.testing.expectEqual(@as(usize, 3), sender.inflight.items.len);
    try std.testing.expectEqual(@as(u32, 1003), sender.next_tsn);

    var reassembled: std.ArrayList(u8) = .empty;
    defer reassembled.deinit(gpa);

    // Parse the concatenated chunks directly.
    var offset: usize = 0;
    var expected_tsn: u32 = 1000;
    while (offset < chunks.len) {
        const length = std.mem.readInt(u16, chunks[offset + 2 ..][0..2], .big);
        const chunk = chunkView(chunks[offset..]);
        const data = parseData(chunk).?;
        try std.testing.expectEqual(expected_tsn, data.tsn);
        try std.testing.expectEqual(@as(u16, 0), data.stream_sequence);
        try reassembled.appendSlice(gpa, data.payload);
        expected_tsn += 1;
        offset += (@as(usize, length) + 3) & ~@as(usize, 3);
    }
    try std.testing.expectEqualStrings(payload, reassembled.items);

    // Acknowledge the first two; the third stays in flight.
    const gaps = [_]GapBlock{.{ .start = 1, .end = 1 }};
    const sack_chunk = try buildSackChunk(gpa, 1000, 65535, &gaps, &.{});
    defer gpa.free(sack_chunk);
    var sack = try parseSack(gpa, .{ .kind = chunk_type.sack, .flags = 0, .value = sack_chunk[4..] });
    defer sack.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), sender.acknowledge(sack));
    const remaining = try sender.retransmit();
    defer gpa.free(remaining);
    try std.testing.expect(remaining.len > 0);
}

test "receiver delivers in order, keeps gaps and reports them" {
    const gpa = std.testing.allocator;
    var receiver = Receiver.init(gpa, 500);
    defer receiver.deinit();

    var messages: std.ArrayList(Message) = .empty;
    defer {
        for (messages.items) |*message| message.deinit(gpa);
        messages.deinit(gpa);
    }

    const first = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 500, 1, 0, ppid.webrtc_string, "one");
    defer gpa.free(first);
    const second = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 501, 1, 1, ppid.webrtc_string, "two");
    defer gpa.free(second);
    const third = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 502, 1, 2, ppid.webrtc_string, "three");
    defer gpa.free(third);

    try receiver.receive(chunkView(first), &messages);
    try receiver.receive(chunkView(third), &messages);

    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expectEqualStrings("one", messages.items[0].payload);

    const sack_chunk = try receiver.buildSack(65535);
    defer gpa.free(sack_chunk);
    var sack = try parseSack(gpa, .{ .kind = chunk_type.sack, .flags = 0, .value = sack_chunk[4..] });
    defer sack.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 500), sack.cumulative_tsn);
    try std.testing.expectEqual(@as(usize, 1), sack.gaps.len);
    try std.testing.expectEqual(@as(u16, 2), sack.gaps[0].start);
    try std.testing.expectEqual(@as(u16, 2), sack.gaps[0].end);

    // The missing TSN arrives: both "two" and "three" are delivered.
    try receiver.receive(chunkView(second), &messages);
    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqualStrings("two", messages.items[1].payload);
    try std.testing.expectEqualStrings("three", messages.items[2].payload);

    const final_sack = try receiver.buildSack(65535);
    defer gpa.free(final_sack);
    var final_parsed = try parseSack(gpa, .{ .kind = chunk_type.sack, .flags = 0, .value = final_sack[4..] });
    defer final_parsed.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 502), final_parsed.cumulative_tsn);
    try std.testing.expectEqual(@as(usize, 0), final_parsed.gaps.len);
}

test "receiver reassembles a fragmented message" {
    const gpa = std.testing.allocator;
    var receiver = Receiver.init(gpa, 10);
    defer receiver.deinit();

    var messages: std.ArrayList(Message) = .empty;
    defer {
        for (messages.items) |*message| message.deinit(gpa);
        messages.deinit(gpa);
    }

    const chunks = [_][]const u8{
        try buildDataChunk(gpa, data_flags.beginning, 10, 0, 0, ppid.webrtc_binary, "abc"),
        try buildDataChunk(gpa, 0, 11, 0, 0, ppid.webrtc_binary, "def"),
        try buildDataChunk(gpa, data_flags.ending, 12, 0, 0, ppid.webrtc_binary, "ghi"),
    };
    defer {
        for (chunks) |chunk| gpa.free(chunk);
    }

    for (chunks) |chunk| {
        try receiver.receive(chunkView(chunk), &messages);
    }

    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expectEqualStrings("abcdefghi", messages.items[0].payload);
    try std.testing.expectEqual(ppid.webrtc_binary, messages.items[0].ppid);
}

test "receiver buffers out-of-order fragments until the gap closes" {
    const gpa = std.testing.allocator;
    var receiver = Receiver.init(gpa, 100);
    defer receiver.deinit();

    var messages: std.ArrayList(Message) = .empty;
    defer {
        for (messages.items) |*message| message.deinit(gpa);
        messages.deinit(gpa);
    }

    const first = try buildDataChunk(gpa, data_flags.beginning, 100, 0, 0, ppid.webrtc_binary, "abc");
    defer gpa.free(first);
    const middle = try buildDataChunk(gpa, 0, 101, 0, 0, ppid.webrtc_binary, "def");
    defer gpa.free(middle);
    const last = try buildDataChunk(gpa, data_flags.ending, 102, 0, 0, ppid.webrtc_binary, "ghi");
    defer gpa.free(last);

    // Arrive as last, first, middle: nothing is delivered until TSN 101 fills
    // the hole, then the three fragments reassemble in TSN order.
    try receiver.receive(chunkView(last), &messages);
    try std.testing.expectEqual(@as(usize, 0), messages.items.len);
    try receiver.receive(chunkView(first), &messages);
    try std.testing.expectEqual(@as(usize, 0), messages.items.len);
    try receiver.receive(chunkView(middle), &messages);

    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expectEqualStrings("abcdefghi", messages.items[0].payload);
    try std.testing.expectEqual(@as(u16, 0), messages.items[0].stream_sequence);
    try std.testing.expectEqual(@as(u32, 102), receiver.cumulativeTsn());
}

test "receiver reports duplicate TSNs without delivering twice" {
    const gpa = std.testing.allocator;
    var receiver = Receiver.init(gpa, 500);
    defer receiver.deinit();

    var messages: std.ArrayList(Message) = .empty;
    defer {
        for (messages.items) |*message| message.deinit(gpa);
        messages.deinit(gpa);
    }

    const one = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 500, 1, 0, ppid.webrtc_string, "one");
    defer gpa.free(one);
    const two = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 501, 1, 1, ppid.webrtc_string, "two");
    defer gpa.free(two);
    const three = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 502, 1, 2, ppid.webrtc_string, "three");
    defer gpa.free(three);

    try receiver.receive(chunkView(one), &messages);
    try receiver.receive(chunkView(one), &messages); // below the cumulative TSN
    try receiver.receive(chunkView(three), &messages);
    try receiver.receive(chunkView(three), &messages); // still pending
    try receiver.receive(chunkView(two), &messages);

    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqualStrings("one", messages.items[0].payload);
    try std.testing.expectEqualStrings("two", messages.items[1].payload);
    try std.testing.expectEqualStrings("three", messages.items[2].payload);

    try std.testing.expectEqual(@as(usize, 2), receiver.duplicates.items.len);
    try std.testing.expectEqual(@as(u32, 500), receiver.duplicates.items[0]);
    try std.testing.expectEqual(@as(u32, 502), receiver.duplicates.items[1]);

    // The next SACK carries both duplicate TSNs and then clears them.
    const sack_chunk = try receiver.buildSack(65535);
    defer gpa.free(sack_chunk);
    var sack = try parseSack(gpa, .{ .kind = chunk_type.sack, .flags = 0, .value = sack_chunk[4..] });
    defer sack.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), sack.duplicates.len);
    try std.testing.expectEqual(@as(u32, 500), sack.duplicates[0]);
    try std.testing.expectEqual(@as(u32, 502), sack.duplicates[1]);
    try std.testing.expectEqual(@as(usize, 0), receiver.duplicates.items.len);
}

test "INIT parameters and DCEP open round trip" {
    const gpa = std.testing.allocator;
    const extensions = [_]u8{ 0, 1, 2, 3, 7, 8, 10, 11, 14, 192 };
    const parameters = [_]ParameterInput{
        .{ .kind = parameter_type.supported_extensions, .value = &extensions },
        .{ .kind = parameter_type.forward_tsn_supported, .value = &.{} },
    };

    const init_chunk = try buildInitChunk(gpa, chunk_type.init, 0xAAAA_BBBB, 131072, 16, 16, 9000, &parameters);
    defer gpa.free(init_chunk);

    const length = std.mem.readInt(u16, init_chunk[2..4], .big);
    var init = try parseInit(gpa, .{ .kind = chunk_type.init, .flags = 0, .value = init_chunk[4 .. 4 + length - 4] });
    defer init.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 0xAAAA_BBBB), init.initiate_tag);
    try std.testing.expectEqual(@as(u32, 131072), init.rwnd);
    try std.testing.expectEqual(@as(u16, 16), init.outbound_streams);
    try std.testing.expectEqual(@as(u32, 9000), init.initial_tsn);
    try std.testing.expectEqual(@as(usize, 2), init.parameters.len);
    try std.testing.expectEqualSlices(u8, &extensions, init.parameters[0].value);

    const open = try dcep.buildOpen(gpa, dcep.channel_type.reliable, 0, 0, "chat", "webrtc");
    defer gpa.free(open);
    try std.testing.expectEqual(@as(usize, 22), open.len);

    const parsed = dcep.parseOpen(open).?;
    try std.testing.expectEqual(dcep.channel_type.reliable, parsed.channel_type);
    try std.testing.expectEqualStrings("chat", parsed.label);
    try std.testing.expectEqualStrings("webrtc", parsed.protocol);
}

test "forward tsn advances the cumulative ack and abandons a stream message" {
    const gpa = std.testing.allocator;
    var receiver = Receiver.init(gpa, 200);
    defer receiver.deinit();

    var messages: std.ArrayList(Message) = .empty;
    defer {
        for (messages.items) |*message| message.deinit(gpa);
        messages.deinit(gpa);
    }

    const first = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 200, 0, 0, 51, "keep");
    defer gpa.free(first);
    try receiver.receive(chunkView(first), &messages);

    const abandoned = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 202, 0, 1, 51, "drop me");
    defer gpa.free(abandoned);
    try receiver.receive(chunkView(abandoned), &messages);

    const after = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 203, 0, 2, 51, "after");
    defer gpa.free(after);
    try receiver.receive(chunkView(after), &messages);

    // TSN 201 is gone; the sender abandons stream 0 / SSN 1 (TSN 202).
    try receiver.forwardTsn(201, &[_]SkippedStream{.{ .stream_id = 0, .stream_sequence = 1 }}, &messages);
    try std.testing.expectEqual(@as(u32, 204), receiver.next_expected_tsn);
    try std.testing.expectEqual(@as(usize, 1), receiver.forwarded);
    try std.testing.expectEqual(@as(usize, 2), messages.items.len);
    try std.testing.expectEqualStrings("keep", messages.items[0].payload);
    try std.testing.expectEqualStrings("after", messages.items[1].payload);

    const chunk = try buildForwardTsnChunk(gpa, 201, &[_]SkippedStream{.{ .stream_id = 0, .stream_sequence = 1 }});
    defer gpa.free(chunk);
    var parsed = try parseForwardTsn(gpa, chunkView(chunk));
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 201), parsed.new_cumulative_tsn);
    try std.testing.expectEqual(@as(usize, 1), parsed.skipped.len);
    try std.testing.expectEqual(@as(u16, 1), parsed.skipped[0].stream_sequence);
}

test "reconfig reset request and response round trip" {
    const gpa = std.testing.allocator;

    const request = try buildOutgoingResetChunk(gpa, 7, 6, 999, &[_]u16{ 1, 2 });
    defer gpa.free(request);
    const view = chunkView(request);
    try std.testing.expectEqual(chunk_type.reconfig, view.kind);
    try std.testing.expectEqual(@as(u16, 24), std.mem.readInt(u16, request[2..4], .big));

    var reset = try parseOutgoingReset(gpa, view);
    defer reset.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 7), reset.request_sequence);
    try std.testing.expectEqual(@as(u32, 6), reset.response_sequence);
    try std.testing.expectEqual(@as(u32, 999), reset.last_tsn);
    try std.testing.expectEqualSlices(u16, &[_]u16{ 1, 2 }, reset.streams);

    const response = try buildReconfigResponseChunk(gpa, 7, reconfig.result.performed);
    defer gpa.free(response);
    const parsed = try parseReconfigResponse(chunkView(response));
    try std.testing.expectEqual(@as(u32, 7), parsed.response_sequence);
    try std.testing.expectEqual(reconfig.result.performed, parsed.result);

    const incoming = try buildIncomingResetChunk(gpa, 8, &[_]u16{3});
    defer gpa.free(incoming);
    var in_reset = try parseIncomingReset(gpa, chunkView(incoming));
    defer in_reset.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 8), in_reset.request_sequence);
    try std.testing.expectEqualSlices(u16, &[_]u16{3}, in_reset.streams);
}

test "add streams request round trips" {
    const gpa = std.testing.allocator;

    const outgoing = try buildAddStreamsChunk(gpa, 11, 4, false);
    defer gpa.free(outgoing);
    const parsed_out = try parseAddStreams(chunkView(outgoing));
    try std.testing.expectEqual(@as(u32, 11), parsed_out.request_sequence);
    try std.testing.expectEqual(@as(u16, 4), parsed_out.count);
    try std.testing.expect(!parsed_out.incoming);

    const incoming = try buildAddStreamsChunk(gpa, 12, 2, true);
    defer gpa.free(incoming);
    const parsed_in = try parseAddStreams(chunkView(incoming));
    try std.testing.expectEqual(@as(u32, 12), parsed_in.request_sequence);
    try std.testing.expectEqual(@as(u16, 2), parsed_in.count);
    try std.testing.expect(parsed_in.incoming);

    // A reset request is not an add-streams parameter.
    const reset = try buildOutgoingResetChunk(gpa, 1, 0, 9, &[_]u16{0});
    defer gpa.free(reset);
    try std.testing.expectError(error.InvalidChunk, parseAddStreams(chunkView(reset)));
}

test "heartbeat ack echoes the heartbeat info" {
    const gpa = std.testing.allocator;
    const info = "probe-payload";

    const heartbeat = try buildHeartbeat(gpa, info);
    defer gpa.free(heartbeat);
    try std.testing.expectEqualStrings(info, try parseHeartbeatInfo(chunkView(heartbeat)));

    const ack = try buildHeartbeatAck(gpa, info);
    defer gpa.free(ack);
    try std.testing.expectEqual(chunk_type.heartbeat_ack, ack[0]);
    try std.testing.expectEqualStrings(info, try parseHeartbeatInfo(chunkView(ack)));
}

test "AUTH covers the whole packet and catches tampering" {
    const gpa = std.testing.allocator;
    const key_bytes = "sctp-shared-key";

    const data_chunk = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 1000, 0, 0, ppid.webrtc_string, "hello auth");
    defer gpa.free(data_chunk);
    const chunks = [_][]const u8{data_chunk};

    const packet = try buildAuthenticatedPacket(gpa, 5000, 5000, 0xAABB_CCDD, &chunks, .{
        .key_id = 1,
        .key = key_bytes,
    });
    defer gpa.free(packet);

    var keyring = Keyring.init(gpa);
    defer keyring.deinit();
    try keyring.put(.{ .id = 1, .bytes = key_bytes });

    try std.testing.expectEqual(AuthStatus.ok, verifyAuth(gpa, packet, &keyring));

    // Without the key the packet cannot be authenticated.
    var empty = Keyring.init(gpa);
    defer empty.deinit();
    try std.testing.expectEqual(AuthStatus.unknown_key, verifyAuth(gpa, packet, &empty));

    // A packet without an AUTH chunk is reported as missing.
    const plain = try buildPacket(gpa, 5000, 5000, 0xAABB_CCDD, &chunks);
    defer gpa.free(plain);
    try std.testing.expectEqual(AuthStatus.missing, verifyAuth(gpa, plain, &keyring));

    // Tampering with the DATA payload invalidates the HMAC even if the CRC is
    // recomputed, because the HMAC covers the checksum-zeroed packet.
    const tampered = try gpa.dupe(u8, packet);
    defer gpa.free(tampered);
    tampered[header_length + 16] ^= 0x01;
    std.mem.writeInt(u32, tampered[8..12], 0, .big);
    std.mem.writeInt(u32, tampered[8..12], packetChecksum(tampered), .big);
    try std.testing.expectEqual(AuthStatus.bad_hmac, verifyAuth(gpa, tampered, &keyring));
}

test "AUTH also supports HMAC-SHA256 and key rotation" {
    const gpa = std.testing.allocator;
    const first_key = "first-key";
    const second_key = "second-key";

    const data_chunk = try buildDataChunk(gpa, data_flags.beginning | data_flags.ending, 1001, 0, 0, ppid.webrtc_binary, "payload");
    defer gpa.free(data_chunk);
    const chunks = [_][]const u8{data_chunk};

    var keyring = Keyring.init(gpa);
    defer keyring.deinit();
    try keyring.put(.{ .id = 1, .bytes = first_key });

    const old_packet = try buildAuthenticatedPacket(gpa, 5001, 5001, 7, &chunks, .{
        .key_id = 1,
        .algorithm = auth.hmac.sha256,
        .key = first_key,
    });
    defer gpa.free(old_packet);
    try std.testing.expectEqual(AuthStatus.ok, verifyAuth(gpa, old_packet, &keyring));

    // Rotate: the old key id disappears and the new one signs the next packet.
    try std.testing.expect(keyring.remove(1));
    try keyring.put(.{ .id = 2, .bytes = second_key });
    try std.testing.expectEqual(AuthStatus.unknown_key, verifyAuth(gpa, old_packet, &keyring));

    const new_packet = try buildAuthenticatedPacket(gpa, 5001, 5001, 8, &chunks, .{
        .key_id = 2,
        .algorithm = auth.hmac.sha256,
        .key = second_key,
    });
    defer gpa.free(new_packet);
    try std.testing.expectEqual(AuthStatus.ok, verifyAuth(gpa, new_packet, &keyring));
}

test "AUTH HMAC matches the independent Python vector" {
    const gpa = std.testing.allocator;
    const key = "sctp-shared-key";

    const data_chunk = try buildDataChunk(
        gpa,
        data_flags.beginning | data_flags.ending,
        1000,
        0,
        0,
        ppid.webrtc_string,
        "hello auth",
    );
    defer gpa.free(data_chunk);
    const chunks = [_][]const u8{data_chunk};

    const sha1_packet = try buildAuthenticatedPacket(gpa, 5000, 5000, 0xAABB_CCDD, &chunks, .{
        .key_id = 1,
        .key = key,
    });
    defer gpa.free(sha1_packet);
    const expected_sha1 = [_]u8{
        0xe6, 0xfb, 0x9a, 0xb8, 0x41, 0x28, 0x65, 0x3b, 0xb4, 0x8a,
        0xc0, 0xf8, 0xa7, 0x34, 0x8f, 0x82, 0xa8, 0xd1, 0x1f, 0x6b,
    };
    try std.testing.expectEqual(@as(usize, 68), sha1_packet.len);
    try std.testing.expectEqualSlices(u8, &expected_sha1, sha1_packet[48..68]);

    const sha256_packet = try buildAuthenticatedPacket(gpa, 5000, 5000, 0xAABB_CCDD, &chunks, .{
        .key_id = 1,
        .algorithm = auth.hmac.sha256,
        .key = key,
    });
    defer gpa.free(sha256_packet);
    const expected_sha256 = [_]u8{
        0x59, 0xc6, 0x4e, 0x01, 0x74, 0x05, 0x27, 0xaa, 0x9c, 0xb5, 0x1e, 0x03,
        0x7e, 0xa2, 0x32, 0xa6, 0x9e, 0x84, 0x2b, 0x29, 0xac, 0xa5, 0x60, 0xcc,
        0x22, 0xb1, 0xc9, 0x6d, 0xfc, 0x81, 0xa4, 0xc6,
    };
    try std.testing.expectEqual(@as(usize, 80), sha256_packet.len);
    try std.testing.expectEqualSlices(u8, &expected_sha256, sha256_packet[48..80]);
}
