//! Minimal AVI (RIFF) container reader.
//!
//! Reference: the format itself, plus `davidapp/rtcbook/ch03/04_AVIPlayer`, whose
//! player is a thin wrapper around OpenCV — it parses nothing, so there is no
//! C++ implementation to mirror. `tools/riff_dump.py` printed the chunk tree
//! this parser is checked against.
//!
//! Scope: enough to walk a file, list its streams, and locate video frames.
//! No decode: the sample video stream is H.264, so frames come out as NAL
//! units. Decoding belongs to the codec lessons.
//!
//! Both `idx1` and the `movi` walk are supported. The index is preferred
//! because it carries key-frame flags, and its offsets are relative to the
//! `movi` fourcc, not to the chunk data — getting that wrong by four bytes
//! silently corrupts every frame.

const std = @import("std");

pub const Error = error{
    NotRiff,
    NotAvi,
    Truncated,
    /// No `hdrl` list or no `avih` chunk.
    MissingHeader,
    /// A chunk declares a size that runs past its parent.
    Malformed,
};

pub const StreamKind = enum { video, audio, other };

pub const Stream = struct {
    /// First two characters of the chunk id, as a number: `00dc` -> 0.
    id: u8,
    kind: StreamKind,
    /// `fccHandler` from `strh`.
    handler: [4]u8,
    /// `dwScale` / `dwRate`: the frame period is scale / rate seconds.
    scale: u32,
    rate: u32,
    /// `dwLength` from `strh`. Often zero in real files; prefer the index.
    length: u32,

    // Video (`BITMAPINFOHEADER`).
    width: u32 = 0,
    height: u32 = 0,
    bit_count: u16 = 0,
    /// `biCompression`, a fourcc such as `H264`.
    compression: [4]u8 = .{ 0, 0, 0, 0 },
    image_size: u32 = 0,

    // Audio (`WAVEFORMATEX`).
    channels: u16 = 0,
    sample_rate: u32 = 0,
    bits_per_sample: u16 = 0,
};

pub const FrameEntry = struct {
    offset: usize,
    size: usize,
    keyframe: bool,
};

pub const File = struct {
    gpa: std.mem.Allocator,

    micro_sec_per_frame: u32,
    total_frames: u32,
    width: u32,
    height: u32,

    streams: []Stream,
    /// Index into `streams` of the first video stream, if any.
    video_stream: ?usize,
    frames: []FrameEntry,

    /// Offset of the `movi` fourcc, which is the base for `idx1` offsets.
    movi_base: usize,
    /// True when `frames` came from `idx1` rather than the chunk walk.
    indexed: bool,

    pub fn deinit(self: *File) void {
        self.gpa.free(self.streams);
        self.gpa.free(self.frames);
        self.* = undefined;
    }

    /// Frame payload, borrowed from the caller's buffer.
    pub fn frameData(self: *const File, data: []const u8, index: usize) ?[]const u8 {
        if (index >= self.frames.len) return null;
        const entry = self.frames[index];
        if (entry.offset + entry.size > data.len) return null;
        return data[entry.offset..][0..entry.size];
    }

    /// Frames per second from the video stream, or from `avih` when the stream
    /// header does not say.
    pub fn fps(self: *const File) f64 {
        if (self.video_stream) |index| {
            const stream = self.streams[index];
            if (stream.scale != 0 and stream.rate != 0) {
                return @as(f64, @floatFromInt(stream.rate)) /
                    @as(f64, @floatFromInt(stream.scale));
            }
        }
        if (self.micro_sec_per_frame == 0) return 0;
        return 1_000_000.0 / @as(f64, @floatFromInt(self.micro_sec_per_frame));
    }

    pub fn keyframeCount(self: *const File) usize {
        var count: usize = 0;
        for (self.frames) |frame| {
            if (frame.keyframe) count += 1;
        }
        return count;
    }
};

pub fn parse(gpa: std.mem.Allocator, data: []const u8) (Error || std.mem.Allocator.Error)!File {
    if (data.len < 12) return error.Truncated;
    if (!std.mem.eql(u8, data[0..4], "RIFF")) return error.NotRiff;
    if (!std.mem.eql(u8, data[8..12], "AVI ")) return error.NotAvi;

    const riff_size = readU32(data, 4);
    const riff_end = @min(data.len, @as(usize, riff_size) + 8);
    if (riff_end <= 12) return error.Truncated;

    var streams: std.ArrayList(Stream) = .empty;
    errdefer streams.deinit(gpa);

    var frames: std.ArrayList(FrameEntry) = .empty;
    errdefer frames.deinit(gpa);

    var result: File = .{
        .gpa = gpa,
        .micro_sec_per_frame = 0,
        .total_frames = 0,
        .width = 0,
        .height = 0,
        .streams = &.{},
        .video_stream = null,
        .frames = &.{},
        .movi_base = 0,
        .indexed = false,
    };

    var saw_header = false;
    var movi_chunks: std.ArrayList(FrameEntry) = .empty;
    defer movi_chunks.deinit(gpa);

    var offset: usize = 12;
    while (offset + 8 <= riff_end) {
        const id = data[offset..][0..4];
        const size = readU32(data, offset + 4);
        const body = offset + 8;
        const body_end = body + size;
        if (body_end > riff_end) return error.Malformed;

        if (std.mem.eql(u8, id, "LIST")) {
            if (size < 4) return error.Malformed;
            const list_type = data[body..][0..4];

            if (std.mem.eql(u8, list_type, "hdrl")) {
                saw_header = true;
                try parseHeaderList(gpa, data, body + 4, body_end, &streams, &result);
            } else if (std.mem.eql(u8, list_type, "movi")) {
                // `idx1` offsets are relative to the 'movi' fourcc itself.
                result.movi_base = body;
                try collectMoviFrames(gpa, data, body + 4, body_end, &movi_chunks);
            }
        } else if (std.mem.eql(u8, id, "idx1")) {
            try parseIndex(gpa, data, body, body_end, result.movi_base, &frames);
        }

        offset = body_end + (size & 1);
    }

    if (!saw_header) return error.MissingHeader;

    if (frames.items.len > 0) {
        result.indexed = true;
    } else {
        // No index: keep the chunks belonging to stream 0 that look like video.
        for (movi_chunks.items) |entry| try frames.append(gpa, entry);
    }

    const stream_slice = try streams.toOwnedSlice(gpa);
    errdefer gpa.free(stream_slice);
    const frame_slice = try frames.toOwnedSlice(gpa);
    errdefer gpa.free(frame_slice);

    result.streams = stream_slice;
    result.frames = frame_slice;

    for (result.streams, 0..) |stream, index| {
        if (stream.kind == .video) {
            result.video_stream = index;
            break;
        }
    }

    return result;
}

fn parseHeaderList(
    gpa: std.mem.Allocator,
    data: []const u8,
    start: usize,
    end: usize,
    streams: *std.ArrayList(Stream),
    result: *File,
) (Error || std.mem.Allocator.Error)!void {
    var offset = start;
    while (offset + 8 <= end) {
        const id = data[offset..][0..4];
        const size = readU32(data, offset + 4);
        const body = offset + 8;
        const body_end = body + size;
        if (body_end > end) return error.Malformed;

        if (std.mem.eql(u8, id, "avih")) {
            if (size < 40) return error.Malformed;
            result.micro_sec_per_frame = readU32(data, body);
            result.total_frames = readU32(data, body + 16);
            result.width = readU32(data, body + 32);
            result.height = readU32(data, body + 36);
        } else if (std.mem.eql(u8, id, "LIST")) {
            if (size < 4) return error.Malformed;
            if (std.mem.eql(u8, data[body..][0..4], "strl")) {
                if (try parseStreamList(data, body + 4, body_end)) |value| {
                    // `hdrl` does not store the stream number; it is implied by
                    // the order of the `strl` lists, which is also the number
                    // used in `movi` chunk ids such as `01wb`.
                    var stream = value;
                    stream.id = @intCast(streams.items.len);
                    try streams.append(gpa, stream);
                }
            }
        }

        offset = body_end + (size & 1);
    }
}

fn parseStreamList(data: []const u8, start: usize, end: usize) Error!?Stream {
    var stream: Stream = .{
        .id = 0,
        .kind = .other,
        .handler = .{ 0, 0, 0, 0 },
        .scale = 0,
        .rate = 0,
        .length = 0,
    };
    var saw_header = false;

    var offset = start;
    while (offset + 8 <= end) {
        const id = data[offset..][0..4];
        const size = readU32(data, offset + 4);
        const body = offset + 8;
        const body_end = body + size;
        if (body_end > end) return error.Malformed;

        if (std.mem.eql(u8, id, "strh")) {
            if (size < 48) return error.Malformed;
            const stream_type = data[body..][0..4];
            stream.kind = if (std.mem.eql(u8, stream_type, "vids"))
                .video
            else if (std.mem.eql(u8, stream_type, "auds"))
                .audio
            else
                .other;
            @memcpy(&stream.handler, data[body + 4 ..][0..4]);
            stream.scale = readU32(data, body + 20);
            stream.rate = readU32(data, body + 24);
            stream.length = readU32(data, body + 32);
            saw_header = true;
        } else if (std.mem.eql(u8, id, "strf")) {
            switch (stream.kind) {
                .video => {
                    if (size < 40) return error.Malformed;
                    stream.width = @intCast(@max(0, readI32(data, body + 4)));
                    stream.height = @intCast(@abs(readI32(data, body + 8)));
                    stream.bit_count = readU16(data, body + 14);
                    @memcpy(&stream.compression, data[body + 16 ..][0..4]);
                    stream.image_size = readU32(data, body + 20);
                },
                .audio => {
                    if (size < 16) return error.Malformed;
                    stream.channels = readU16(data, body + 2);
                    stream.sample_rate = readU32(data, body + 4);
                    stream.bits_per_sample = readU16(data, body + 14);
                },
                .other => {},
            }
        }

        offset = body_end + (size & 1);
    }

    if (!saw_header) return null;
    return stream;
}

/// Collects `NNdc` / `NNdb` chunks for stream 0 as a fallback when there is no
/// `idx1`. Everything is treated as a key frame in that case, since the flag
/// only exists in the index.
fn collectMoviFrames(
    gpa: std.mem.Allocator,
    data: []const u8,
    start: usize,
    end: usize,
    frames: *std.ArrayList(FrameEntry),
) (Error || std.mem.Allocator.Error)!void {
    var offset = start;
    while (offset + 8 <= end) {
        const id = data[offset..][0..4];
        const size = readU32(data, offset + 4);
        const body = offset + 8;
        const body_end = body + size;
        if (body_end > end) return error.Malformed;

        if (isVideoChunk(id) and streamId(id) == 0) {
            try frames.append(gpa, .{
                .offset = body,
                .size = size,
                .keyframe = true,
            });
        }

        offset = body_end + (size & 1);
    }
}

fn parseIndex(
    gpa: std.mem.Allocator,
    data: []const u8,
    start: usize,
    end: usize,
    movi_base: usize,
    frames: *std.ArrayList(FrameEntry),
) (Error || std.mem.Allocator.Error)!void {
    var offset = start;
    while (offset + 16 <= end) {
        const id = data[offset..][0..4];
        const flags = readU32(data, offset + 4);
        const chunk_offset = readU32(data, offset + 8);
        const size = readU32(data, offset + 12);

        if (isVideoChunk(id) and streamId(id) == 0) {
            // The offset points at the chunk header, so the payload starts
            // eight bytes later. Being four bytes off here yields plausible
            // looking but wrong NAL units.
            try frames.append(gpa, .{
                .offset = movi_base + chunk_offset + 8,
                .size = size,
                .keyframe = (flags & aviif_keyframe) != 0,
            });
        }

        offset += 16;
    }
}

/// `AVIIF_KEYFRAME`.
pub const aviif_keyframe: u32 = 0x10;

/// `00dc` (compressed) or `00db` (uncompressed), for any stream number.
fn isVideoChunk(id: []const u8) bool {
    if (id.len != 4) return false;
    const suffix = id[2..4];
    return std.mem.eql(u8, suffix, "dc") or std.mem.eql(u8, suffix, "db");
}

fn streamId(id: []const u8) u8 {
    const high = id[0] -% '0';
    const low = id[1] -% '0';
    if (high > 9 or low > 9) return 0xFF;
    return high * 10 + low;
}

fn readU16(data: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, data[offset..][0..2], .little);
}

fn readU32(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .little);
}

fn readI32(data: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, data[offset..][0..4], .little);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Builds a small but structurally valid AVI with two video frames and an
/// index, so the parser is tested without depending on an external checkout.
const Sample = struct {
    bytes: []u8,
    gpa: std.mem.Allocator,

    fn deinit(self: Sample) void {
        self.gpa.free(self.bytes);
    }
};

fn appendU16(list: *std.ArrayList(u8), gpa: std.mem.Allocator, value: u16) !void {
    var buffer: [2]u8 = undefined;
    std.mem.writeInt(u16, &buffer, value, .little);
    try list.appendSlice(gpa, &buffer);
}

fn appendU32(list: *std.ArrayList(u8), gpa: std.mem.Allocator, value: u32) !void {
    var buffer: [4]u8 = undefined;
    std.mem.writeInt(u32, &buffer, value, .little);
    try list.appendSlice(gpa, &buffer);
}

fn buildSample(gpa: std.mem.Allocator) !Sample {
    const first_frame = [_]u8{ 0x00, 0x00, 0x00, 0x01, 0x67, 0xAA };
    // Both frames are an even number of bytes, which keeps the sample free of
    // pad bytes; the real file exercises padding, this fixture does not.
    const second_frame = [_]u8{ 0x00, 0x00, 0x00, 0x01, 0x41, 0xBB };

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);

    try body.appendSlice(gpa, "AVI ");

    // LIST hdrl
    {
        var hdrl: std.ArrayList(u8) = .empty;
        defer hdrl.deinit(gpa);
        try hdrl.appendSlice(gpa, "hdrl");

        // avih
        var avih: std.ArrayList(u8) = .empty;
        defer avih.deinit(gpa);
        try appendU32(&avih, gpa, 33333); // micro sec per frame
        try appendU32(&avih, gpa, 0);
        try appendU32(&avih, gpa, 0);
        try appendU32(&avih, gpa, 0);
        try appendU32(&avih, gpa, 2); // total frames
        try appendU32(&avih, gpa, 0);
        try appendU32(&avih, gpa, 1); // streams
        try appendU32(&avih, gpa, 0);
        try appendU32(&avih, gpa, 16); // width
        try appendU32(&avih, gpa, 8); // height
        try appendU32(&avih, gpa, 0);
        try appendU32(&avih, gpa, 0);
        try appendU32(&avih, gpa, 0);
        try appendU32(&avih, gpa, 0);

        try hdrl.appendSlice(gpa, "avih");
        try appendU32(&hdrl, gpa, @intCast(avih.items.len));
        try hdrl.appendSlice(gpa, avih.items);

        // LIST strl
        {
            var strl: std.ArrayList(u8) = .empty;
            defer strl.deinit(gpa);
            try strl.appendSlice(gpa, "strl");

            var strh: std.ArrayList(u8) = .empty;
            defer strh.deinit(gpa);
            try strh.appendSlice(gpa, "vids");
            try strh.appendSlice(gpa, "MJPG");
            try appendU32(&strh, gpa, 0); // flags
            try appendU16(&strh, gpa, 0); // priority
            try appendU16(&strh, gpa, 0); // language
            try appendU32(&strh, gpa, 0); // initial frames
            try appendU32(&strh, gpa, 1); // scale
            try appendU32(&strh, gpa, 25); // rate
            try appendU32(&strh, gpa, 0); // start
            try appendU32(&strh, gpa, 2); // length
            try appendU32(&strh, gpa, 0); // suggested buffer
            try appendU32(&strh, gpa, 0); // quality
            try appendU32(&strh, gpa, 0); // sample size
            try appendU16(&strh, gpa, 0); // rcFrame
            try appendU16(&strh, gpa, 0);
            try appendU16(&strh, gpa, 16);
            try appendU16(&strh, gpa, 8);

            var strf: std.ArrayList(u8) = .empty;
            defer strf.deinit(gpa);
            try appendU32(&strf, gpa, 40); // biSize
            try appendU32(&strf, gpa, 16); // biWidth
            try appendU32(&strf, gpa, 8); // biHeight
            try appendU16(&strf, gpa, 1); // biPlanes
            try appendU16(&strf, gpa, 24); // biBitCount
            try strf.appendSlice(gpa, "MJPG"); // biCompression
            try appendU32(&strf, gpa, 384); // biSizeImage
            try appendU32(&strf, gpa, 0);
            try appendU32(&strf, gpa, 0);
            try appendU32(&strf, gpa, 0);
            try appendU32(&strf, gpa, 0);

            try strl.appendSlice(gpa, "strh");
            try appendU32(&strl, gpa, @intCast(strh.items.len));
            try strl.appendSlice(gpa, strh.items);
            try strl.appendSlice(gpa, "strf");
            try appendU32(&strl, gpa, @intCast(strf.items.len));
            try strl.appendSlice(gpa, strf.items);

            try hdrl.appendSlice(gpa, "LIST");
            try appendU32(&hdrl, gpa, @intCast(strl.items.len));
            try hdrl.appendSlice(gpa, strl.items);
        }

        try body.appendSlice(gpa, "LIST");
        try appendU32(&body, gpa, @intCast(hdrl.items.len));
        try body.appendSlice(gpa, hdrl.items);
    }

    // LIST movi, remembering where the 'movi' fourcc lands.
    var movi_base: usize = 0;
    {
        var movi: std.ArrayList(u8) = .empty;
        defer movi.deinit(gpa);
        try movi.appendSlice(gpa, "movi");

        try movi.appendSlice(gpa, "00dc");
        try appendU32(&movi, gpa, first_frame.len);
        try movi.appendSlice(gpa, &first_frame);

        try movi.appendSlice(gpa, "00dc");
        try appendU32(&movi, gpa, second_frame.len);
        try movi.appendSlice(gpa, &second_frame);

        // The base is the 'movi' fourcc, which sits 8 bytes into the LIST.
        movi_base = 12 + body.items.len + 8;
        try body.appendSlice(gpa, "LIST");
        try appendU32(&body, gpa, @intCast(movi.items.len));
        try body.appendSlice(gpa, movi.items);
    }

    // idx1
    {
        var index: std.ArrayList(u8) = .empty;
        defer index.deinit(gpa);

        try index.appendSlice(gpa, "00dc");
        try appendU32(&index, gpa, aviif_keyframe);
        try appendU32(&index, gpa, 4); // offset of the first chunk body, relative to 'movi'
        try appendU32(&index, gpa, first_frame.len);

        try index.appendSlice(gpa, "00dc");
        try appendU32(&index, gpa, 0); // not a key frame
        try appendU32(&index, gpa, 4 + 8 + first_frame.len);
        try appendU32(&index, gpa, second_frame.len);

        try body.appendSlice(gpa, "idx1");
        try appendU32(&body, gpa, @intCast(index.items.len));
        try body.appendSlice(gpa, index.items);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "RIFF");
    try appendU32(&out, gpa, @intCast(body.items.len));
    try out.appendSlice(gpa, body.items);

    return .{ .bytes = try out.toOwnedSlice(gpa), .gpa = gpa };
}

test "parses a well formed sample" {
    const gpa = std.testing.allocator;
    const sample = try buildSample(gpa);
    defer sample.deinit();

    var file = try parse(gpa, sample.bytes);
    defer file.deinit();

    try std.testing.expectEqual(@as(u32, 33333), file.micro_sec_per_frame);
    try std.testing.expectEqual(@as(u32, 16), file.width);
    try std.testing.expectEqual(@as(u32, 8), file.height);
    try std.testing.expectEqual(@as(usize, 1), file.streams.len);
    try std.testing.expectEqual(StreamKind.video, file.streams[0].kind);
    try std.testing.expectEqualSlices(u8, "MJPG", &file.streams[0].handler);
    try std.testing.expectEqual(@as(u16, 24), file.streams[0].bit_count);
    try std.testing.expectEqual(@as(f64, 25.0), file.fps());
    try std.testing.expect(file.indexed);
}

test "the index gives frame offsets and key frame flags" {
    const gpa = std.testing.allocator;
    const sample = try buildSample(gpa);
    defer sample.deinit();

    var file = try parse(gpa, sample.bytes);
    defer file.deinit();

    try std.testing.expectEqual(@as(usize, 2), file.frames.len);
    try std.testing.expect(file.frames[0].keyframe);
    try std.testing.expect(!file.frames[1].keyframe);
    try std.testing.expectEqual(@as(usize, 1), file.keyframeCount());

    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x01, 0x67, 0xAA }, file.frameData(sample.bytes, 0).?);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x01, 0x41, 0xBB }, file.frameData(sample.bytes, 1).?);
    try std.testing.expect(file.frameData(sample.bytes, 2) == null);
}

test "without an index the movi walk still finds frames" {
    const gpa = std.testing.allocator;
    const sample = try buildSample(gpa);
    defer sample.deinit();

    // Drop the idx1 chunk by truncating at its start.
    const index_at = std.mem.lastIndexOf(u8, sample.bytes, "idx1").?;
    var file = try parse(gpa, sample.bytes[0..index_at]);
    defer file.deinit();

    try std.testing.expect(!file.indexed);
    try std.testing.expectEqual(@as(usize, 2), file.frames.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x01, 0x67, 0xAA }, file.frameData(sample.bytes, 0).?);
}

test "rejects things that are not AVI" {
    try std.testing.expectError(error.Truncated, parse(std.testing.allocator, "RIFF"));
    try std.testing.expectError(error.NotRiff, parse(std.testing.allocator, "XXXX\x00\x00\x00\x00AVI "));
    try std.testing.expectError(error.NotAvi, parse(std.testing.allocator, "RIFF\x00\x00\x00\x00WAVE"));
}

test "a chunk that overruns its parent is malformed" {
    const gpa = std.testing.allocator;
    const sample = try buildSample(gpa);
    defer sample.deinit();

    var broken = try gpa.dupe(u8, sample.bytes);
    defer gpa.free(broken);

    // Blow up the size of the first LIST.
    std.mem.writeInt(u32, broken[16..20], 0xFFFF, .little);
    try std.testing.expectError(error.Malformed, parse(gpa, broken));
}

test "a missing hdrl is reported as a missing header" {
    const gpa = std.testing.allocator;
    const sample = try buildSample(gpa);
    defer sample.deinit();

    var broken = try gpa.dupe(u8, sample.bytes);
    defer gpa.free(broken);

    // Rename the list type so it is no longer recognised as a header.
    @memcpy(broken[20..24], "xxxx");
    try std.testing.expectError(error.MissingHeader, parse(gpa, broken));
}

test "stream id decoding" {
    try std.testing.expectEqual(@as(u8, 0), streamId("00dc"));
    try std.testing.expectEqual(@as(u8, 1), streamId("01wb"));
    try std.testing.expectEqual(@as(u8, 10), streamId("10dc"));
    try std.testing.expectEqual(@as(u8, 0xFF), streamId("xxdc"));
}
