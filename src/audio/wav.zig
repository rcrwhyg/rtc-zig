//! RIFF/WAVE parsing and canonical PCM encoding.
//!
//! Provenance: toc-topic (4.1.3 WAV file) + external-spec (RIFF/WAVE) +
//! project-original. The reference repository has no WAV code.
//!
//! Parsing borrows the input: `Info.data(bytes)` points into the caller's
//! buffer, so a 200 MB file is never copied. Chunks are iterated, never
//! assumed to be in a fixed order, and odd-sized chunks are padded to an even
//! boundary.

const std = @import("std");
const format = @import("format.zig");

pub const Error = error{
    NotRiff,
    NotWave,
    Truncated,
    MissingFmt,
    MissingData,
    UnsupportedFormat,
    /// `blockAlign` disagrees with channels × bytes per sample.
    InconsistentBlockAlign,
    /// `byteRate` disagrees with sampleRate × blockAlign.
    InconsistentByteRate,
    /// The data chunk does not contain whole frames.
    PartialFrame,
    EmptyFormat,
    /// The encoded file would exceed the 32-bit RIFF size field.
    TooLarge,
};

pub const Info = struct {
    format: format.AudioFormat,
    /// Offset of the first `data` chunk payload.
    data_offset: usize,
    data_size: usize,
    /// `fact` chunk sample count, when present.
    fact_samples: ?u32 = null,
    /// WAVE_FORMAT_EXTENSIBLE speaker mask, when present.
    channel_mask: ?u32 = null,
    /// WAVE_FORMAT_EXTENSIBLE valid bits, when present.
    valid_bits: ?u16 = null,

    pub fn data(self: Info, bytes: []const u8) []const u8 {
        return bytes[self.data_offset..][0..self.data_size];
    }

    pub fn frameCount(self: Info) usize {
        return self.format.framesForBytes(self.data_size) catch 0;
    }
};

const wFormatPcm: u16 = 1;
const wFormatFloat: u16 = 3;
const wFormatExtensible: u16 = 0xFFFE;

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

pub fn parse(bytes: []const u8) Error!Info {
    if (bytes.len < 12) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..4], "RIFF")) return error.NotRiff;
    if (!std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWave;

    var result: ?Info = null;
    var data_offset: ?usize = null;
    var data_size: usize = 0;
    var fact_samples: ?u32 = null;

    var position: usize = 12;
    while (position + 8 <= bytes.len) {
        const id = bytes[position..][0..4];
        const size: usize = readU32(bytes, position + 4);
        const payload_start = position + 8;
        if (size > bytes.len - payload_start) return error.Truncated;
        const payload = bytes[payload_start..][0..size];

        if (std.mem.eql(u8, id, "fmt ")) {
            if (result == null) result = try parseFmt(payload);
        } else if (std.mem.eql(u8, id, "data")) {
            if (data_offset == null) {
                data_offset = payload_start;
                data_size = size;
            }
        } else if (std.mem.eql(u8, id, "fact")) {
            if (size >= 4) fact_samples = readU32(payload, 0);
        }

        // Chunks are padded to an even length; the size field excludes the pad.
        position = payload_start + size + (size & 1);
    }

    var info = result orelse return error.MissingFmt;
    const offset = data_offset orelse return error.MissingData;
    _ = info.format.framesForBytes(data_size) catch return error.PartialFrame;

    info.data_offset = offset;
    info.data_size = data_size;
    info.fact_samples = fact_samples;
    return info;
}

fn parseFmt(payload: []const u8) Error!Info {
    if (payload.len < 16) return error.Truncated;

    var tag = readU16(payload, 0);
    const channels = readU16(payload, 2);
    const sample_rate = readU32(payload, 4);
    const byte_rate = readU32(payload, 8);
    const block_align = readU16(payload, 12);
    const bits = readU16(payload, 14);

    var channel_mask: ?u32 = null;
    var valid_bits: ?u16 = null;

    if (tag == wFormatExtensible) {
        if (payload.len < 40) return error.Truncated;
        const extra_size = readU16(payload, 16);
        if (extra_size < 22) return error.UnsupportedFormat;
        valid_bits = readU16(payload, 18);
        channel_mask = readU32(payload, 20);
        // The sub-format GUID starts with the original format tag.
        tag = readU16(payload, 24);
    }

    const sample_format: format.SampleFormat = switch (tag) {
        wFormatPcm => switch (bits) {
            8 => .u8,
            16 => .s16,
            24 => .s24,
            32 => .s32,
            else => return error.UnsupportedFormat,
        },
        wFormatFloat => switch (bits) {
            32 => .f32,
            else => return error.UnsupportedFormat,
        },
        else => return error.UnsupportedFormat,
    };

    // A valid-bits value below the container size means the samples are
    // left-aligned inside a wider word; that representation is not modelled.
    if (valid_bits) |value| {
        if (value != 0 and value != bits) return error.UnsupportedFormat;
    }

    const audio_format: format.AudioFormat = .{
        .sample_rate = sample_rate,
        .channels = channels,
        .sample_format = sample_format,
    };
    try audio_format.validate();

    if (block_align != audio_format.bytesPerFrame()) return error.InconsistentBlockAlign;
    const expected_byte_rate = @as(u64, sample_rate) * block_align;
    if (@as(u64, byte_rate) != expected_byte_rate) return error.InconsistentByteRate;

    return .{
        .format = audio_format,
        .data_offset = 0,
        .data_size = 0,
        .channel_mask = channel_mask,
        .valid_bits = valid_bits,
    };
}

fn appendU16(list: *std.ArrayList(u8), gpa: std.mem.Allocator, value: u16) !void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, value, .little);
    try list.appendSlice(gpa, &bytes);
}

fn appendU32(list: *std.ArrayList(u8), gpa: std.mem.Allocator, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try list.appendSlice(gpa, &bytes);
}

/// Encodes raw interleaved PCM as a canonical 44-byte-header WAV.
pub fn encodePcm(
    gpa: std.mem.Allocator,
    audio_format: format.AudioFormat,
    pcm: []const u8,
) (Error || std.mem.Allocator.Error)![]u8 {
    try audio_format.validate();
    _ = audio_format.framesForBytes(pcm.len) catch return error.PartialFrame;
    if (pcm.len > std.math.maxInt(u32) - 36) return error.TooLarge;

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try list.ensureTotalCapacity(gpa, 44 + pcm.len);

    const block_align: u16 = @intCast(audio_format.bytesPerFrame());
    const byte_rate: u32 = @intCast(@as(u64, audio_format.sample_rate) * block_align);
    const tag: u16 = if (audio_format.sample_format.isFloat()) wFormatFloat else wFormatPcm;
    const bits: u16 = audio_format.sample_format.bits();

    try list.appendSlice(gpa, "RIFF");
    try appendU32(&list, gpa, @intCast(36 + pcm.len));
    try list.appendSlice(gpa, "WAVE");
    try list.appendSlice(gpa, "fmt ");
    try appendU32(&list, gpa, 16);
    try appendU16(&list, gpa, tag);
    try appendU16(&list, gpa, audio_format.channels);
    try appendU32(&list, gpa, audio_format.sample_rate);
    try appendU32(&list, gpa, byte_rate);
    try appendU16(&list, gpa, block_align);
    try appendU16(&list, gpa, bits);
    try list.appendSlice(gpa, "data");
    try appendU32(&list, gpa, @intCast(pcm.len));
    try list.appendSlice(gpa, pcm);

    return list.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn sampleBytes16(gpa: std.mem.Allocator, values: []const i16) ![]u8 {
    const bytes = try gpa.alloc(u8, values.len * 2);
    for (values, 0..) |value, index| {
        std.mem.writeInt(i16, bytes[index * 2 ..][0..2], value, .little);
    }
    return bytes;
}

test "encode and parse round trip" {
    const gpa = std.testing.allocator;
    const values = [_]i16{ 0, 1000, -1000, 32767, -32768, 42 };
    const pcm = try sampleBytes16(gpa, &values);
    defer gpa.free(pcm);

    const audio_format: format.AudioFormat = .{ .sample_rate = 48_000, .channels = 2, .sample_format = .s16 };
    const wav = try encodePcm(gpa, audio_format, pcm);
    defer gpa.free(wav);

    const info = try parse(wav);
    try std.testing.expectEqual(audio_format, info.format);
    try std.testing.expectEqual(@as(usize, 3), info.frameCount());
    try std.testing.expectEqualSlices(u8, pcm, info.data(wav));
    try std.testing.expectEqual(@as(?u32, null), info.fact_samples);
}

test "odd data and unknown chunks are padded and skipped" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);

    try list.appendSlice(gpa, "RIFF");
    try appendU32(&list, gpa, 0); // size is not used by the parser
    try list.appendSlice(gpa, "WAVE");

    // Odd-sized JUNK chunk: three bytes plus one pad byte.
    try list.appendSlice(gpa, "JUNK");
    try appendU32(&list, gpa, 3);
    try list.appendSlice(gpa, "abc");
    try list.append(gpa, 0);

    try list.appendSlice(gpa, "fmt ");
    try appendU32(&list, gpa, 16);
    try appendU16(&list, gpa, 1);
    try appendU16(&list, gpa, 1);
    try appendU32(&list, gpa, 8000);
    try appendU32(&list, gpa, 8000);
    try appendU16(&list, gpa, 1);
    try appendU16(&list, gpa, 8);

    // Three samples: odd size, one pad byte.
    try list.appendSlice(gpa, "data");
    try appendU32(&list, gpa, 3);
    try list.appendSlice(gpa, &.{ 0, 128, 255 });
    try list.append(gpa, 0);

    const info = try parse(list.items);
    try std.testing.expectEqual(@as(u32, 8000), info.format.sample_rate);
    try std.testing.expectEqual(@as(u16, 1), info.format.channels);
    try std.testing.expectEqual(format.SampleFormat.u8, info.format.sample_format);
    try std.testing.expectEqual(@as(usize, 3), info.frameCount());
    try std.testing.expectEqualSlices(u8, &.{ 0, 128, 255 }, info.data(list.items));
}

test "extensible format resolves the sub-format tag" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);

    try list.appendSlice(gpa, "RIFF");
    try appendU32(&list, gpa, 0);
    try list.appendSlice(gpa, "WAVE");

    try list.appendSlice(gpa, "fmt ");
    try appendU32(&list, gpa, 40);
    try appendU16(&list, gpa, 0xFFFE); // extensible
    try appendU16(&list, gpa, 2); // channels
    try appendU32(&list, gpa, 48_000);
    try appendU32(&list, gpa, 192_000);
    try appendU16(&list, gpa, 4);
    try appendU16(&list, gpa, 16);
    try appendU16(&list, gpa, 22); // cbSize
    try appendU16(&list, gpa, 16); // valid bits
    try appendU32(&list, gpa, 3); // L | R
    // 16-byte SubFormat GUID, first two bytes = PCM tag.
    try appendU16(&list, gpa, 1);
    try list.appendSlice(gpa, &.{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71 });

    try list.appendSlice(gpa, "data");
    try appendU32(&list, gpa, 4);
    try list.appendSlice(gpa, &.{ 1, 2, 3, 4 });

    const info = try parse(list.items);
    try std.testing.expectEqual(format.SampleFormat.s16, info.format.sample_format);
    try std.testing.expectEqual(@as(?u32, 3), info.channel_mask);
    try std.testing.expectEqual(@as(?u16, 16), info.valid_bits);
}

test "malformed headers are rejected" {
    try std.testing.expectError(error.NotRiff, parse("NOPE1234WAVE"));
    try std.testing.expectError(error.NotWave, parse("RIFF1234NOPE"));

    // RIFF/WAVE with no chunks.
    const empty = "RIFF\x00\x00\x00\x00WAVE";
    try std.testing.expectError(error.MissingFmt, parse(empty));

    // fmt present, data missing.
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "RIFF");
    try appendU32(&list, gpa, 0);
    try list.appendSlice(gpa, "WAVE");
    try list.appendSlice(gpa, "fmt ");
    try appendU32(&list, gpa, 16);
    try appendU16(&list, gpa, 1);
    try appendU16(&list, gpa, 1);
    try appendU32(&list, gpa, 8000);
    try appendU32(&list, gpa, 8000);
    try appendU16(&list, gpa, 1);
    try appendU16(&list, gpa, 8);
    try std.testing.expectError(error.MissingData, parse(list.items));
}
