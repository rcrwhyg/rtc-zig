//! MP4 / ISO base media file box parser and sample table builder.
//!
//! Provenance: toc-topic (6.3.2 MP4 file format) + external-spec
//! (ISO/IEC 14496-12) + project-original. The reference
//! `Common/File/DMP4File.*` is a placeholder, so this is an independent
//! implementation.
//!
//! The parser walks the box tree (`ftyp`, `moov`, `trak`, `mdia`, `minf`,
//! `stbl`), reads the timing/size/chunk tables and expands them into a flat
//! sample list. It does not decode video or audio and does not support
//! fragmented MP4 (`moof`) yet.

const std = @import("std");

pub const Error = error{
    Truncated,
    InvalidBox,
    NoTracks,
    InvalidSampleTable,
} || std.mem.Allocator.Error;

pub const Sample = struct {
    /// Absolute file offset of the sample payload.
    offset: u64,
    size: u32,
    /// Decode timestamp in the track timescale.
    dts: u64,
    duration: u32,
    keyframe: bool,
};

pub const Track = struct {
    id: u32,
    handler: [4]u8,
    codec: [4]u8,
    timescale: u32,
    duration: u64,
    width: u32,
    height: u32,
    samples: []Sample,
};

pub const File = struct {
    gpa: std.mem.Allocator,
    brand: [4]u8,
    minor_version: u32,
    timescale: u32,
    duration: u64,
    tracks: []Track,

    pub fn deinit(self: *File) void {
        for (self.tracks) |track| self.gpa.free(track.samples);
        self.gpa.free(self.tracks);
        self.* = undefined;
    }

    pub fn totalSamples(self: *const File) usize {
        var total: usize = 0;
        for (self.tracks) |track| total += track.samples.len;
        return total;
    }
};

const Box = struct {
    kind: [4]u8,
    data_start: usize,
    end: usize,
};

const TimeEntry = struct { count: u32, delta: u32 };
const SampleToChunk = struct { first_chunk: u32, samples_per_chunk: u32 };

const TrackData = struct {
    id: u32 = 0,
    handler: [4]u8 = .{ 0, 0, 0, 0 },
    codec: [4]u8 = .{ 0, 0, 0, 0 },
    timescale: u32 = 0,
    duration: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    sample_count: u32 = 0,
    uniform_size: u32 = 0,
    stts: std.ArrayList(TimeEntry) = .empty,
    stsc: std.ArrayList(SampleToChunk) = .empty,
    sizes: std.ArrayList(u32) = .empty,
    chunks: std.ArrayList(u64) = .empty,
    sync: std.ArrayList(u32) = .empty,

    fn deinit(self: *TrackData, gpa: std.mem.Allocator) void {
        self.stts.deinit(gpa);
        self.stsc.deinit(gpa);
        self.sizes.deinit(gpa);
        self.chunks.deinit(gpa);
        self.sync.deinit(gpa);
    }
};

fn eql(a: [4]u8, b: []const u8) bool {
    return std.mem.eql(u8, &a, b);
}

fn readU16(data: []const u8, offset: usize) Error!u16 {
    if (offset + 2 > data.len) return error.Truncated;
    return std.mem.readInt(u16, data[offset..][0..2], .big);
}

fn readU32(data: []const u8, offset: usize) Error!u32 {
    if (offset + 4 > data.len) return error.Truncated;
    return std.mem.readInt(u32, data[offset..][0..4], .big);
}

fn readU64(data: []const u8, offset: usize) Error!u64 {
    if (offset + 8 > data.len) return error.Truncated;
    return std.mem.readInt(u64, data[offset..][0..8], .big);
}

fn nextBox(data: []const u8, offset: usize) Error!?Box {
    if (offset == data.len) return null;
    if (offset + 8 > data.len) return error.Truncated;

    var size: u64 = try readU32(data, offset);
    const kind: [4]u8 = data[offset + 4 ..][0..4].*;
    var header: usize = 8;

    if (size == 1) {
        if (offset + 16 > data.len) return error.Truncated;
        size = try readU64(data, offset + 8);
        header = 16;
    } else if (size == 0) {
        size = data.len - offset;
    }

    if (size < header) return error.InvalidBox;
    const size_usize: usize = @intCast(size);
    if (size_usize > data.len - offset) return error.Truncated;

    return .{
        .kind = kind,
        .data_start = offset + header,
        .end = offset + size_usize,
    };
}

fn moveToNextBox(data: []const u8, box: Box) Error!usize {
    _ = data;
    return box.end;
}

pub fn parse(gpa: std.mem.Allocator, data: []const u8) Error!File {
    var brand: [4]u8 = .{ 0, 0, 0, 0 };
    var minor_version: u32 = 0;
    var timescale: u32 = 0;
    var duration: u64 = 0;

    var tracks: std.ArrayList(Track) = .empty;
    errdefer {
        for (tracks.items) |track| gpa.free(track.samples);
        tracks.deinit(gpa);
    }

    var offset: usize = 0;
    while (offset < data.len) {
        const box = (try nextBox(data, offset)) orelse break;

        if (eql(box.kind, "ftyp")) {
            if (box.data_start + 4 <= box.end) {
                brand = data[box.data_start..][0..4].*;
                minor_version = try readU32(data, box.data_start + 4);
            }
        } else if (eql(box.kind, "moov")) {
            var child_offset = box.data_start;
            while (child_offset < box.end) {
                const child = (try nextBox(data, child_offset)) orelse break;
                if (eql(child.kind, "mvhd")) {
                    try parseMvhd(data, child, &timescale, &duration);
                } else if (eql(child.kind, "trak")) {
                    if (try parseTrak(gpa, data, child)) |track| {
                        try tracks.append(gpa, track);
                    }
                }
                child_offset = try moveToNextBox(data, child);
            }
        }

        offset = try moveToNextBox(data, box);
    }

    if (tracks.items.len == 0) return error.NoTracks;

    return .{
        .gpa = gpa,
        .brand = brand,
        .minor_version = minor_version,
        .timescale = timescale,
        .duration = duration,
        .tracks = try tracks.toOwnedSlice(gpa),
    };
}

fn parseMvhd(data: []const u8, box: Box, timescale: *u32, duration: *u64) Error!void {
    const version = data[box.data_start];
    if (version == 1) {
        timescale.* = try readU32(data, box.data_start + 20);
        duration.* = try readU64(data, box.data_start + 24);
    } else {
        timescale.* = try readU32(data, box.data_start + 12);
        duration.* = try readU32(data, box.data_start + 16);
    }
}

fn parseTrak(gpa: std.mem.Allocator, data: []const u8, box: Box) Error!?Track {
    var td: TrackData = .{};
    defer td.deinit(gpa);

    var offset = box.data_start;
    while (offset < box.end) {
        const child = (try nextBox(data, offset)) orelse break;
        if (eql(child.kind, "tkhd")) {
            try parseTkhd(data, child, &td);
        } else if (eql(child.kind, "mdia")) {
            try parseMdia(gpa, data, child, &td);
        }
        offset = try moveToNextBox(data, child);
    }

    if (td.sample_count == 0 or td.handler[0] == 0) return null;

    const samples = try buildSamples(gpa, &td);
    return Track{
        .id = td.id,
        .handler = td.handler,
        .codec = td.codec,
        .timescale = td.timescale,
        .duration = td.duration,
        .width = td.width,
        .height = td.height,
        .samples = samples,
    };
}

fn parseTkhd(data: []const u8, box: Box, td: *TrackData) Error!void {
    const version = data[box.data_start];
    if (version == 1) {
        td.id = try readU32(data, box.data_start + 20);
        td.duration = try readU64(data, box.data_start + 28);
        td.width = (try readU32(data, box.data_start + 88)) >> 16;
        td.height = (try readU32(data, box.data_start + 92)) >> 16;
    } else {
        td.id = try readU32(data, box.data_start + 12);
        td.duration = try readU32(data, box.data_start + 20);
        td.width = (try readU32(data, box.data_start + 76)) >> 16;
        td.height = (try readU32(data, box.data_start + 80)) >> 16;
    }
}

fn parseMdia(gpa: std.mem.Allocator, data: []const u8, box: Box, td: *TrackData) Error!void {
    var offset = box.data_start;
    while (offset < box.end) {
        const child = (try nextBox(data, offset)) orelse break;
        if (eql(child.kind, "mdhd")) {
            const version = data[child.data_start];
            if (version == 1) {
                td.timescale = try readU32(data, child.data_start + 20);
                td.duration = try readU64(data, child.data_start + 24);
            } else {
                td.timescale = try readU32(data, child.data_start + 12);
                td.duration = try readU32(data, child.data_start + 16);
            }
        } else if (eql(child.kind, "hdlr")) {
            if (child.data_start + 12 <= child.end) {
                td.handler = data[child.data_start + 8 ..][0..4].*;
            }
        } else if (eql(child.kind, "minf")) {
            try parseMinf(gpa, data, child, td);
        }
        offset = try moveToNextBox(data, child);
    }
}

fn parseMinf(gpa: std.mem.Allocator, data: []const u8, box: Box, td: *TrackData) Error!void {
    var offset = box.data_start;
    while (offset < box.end) {
        const child = (try nextBox(data, offset)) orelse break;
        if (eql(child.kind, "stbl")) {
            try parseStbl(gpa, data, child, td);
        }
        offset = try moveToNextBox(data, child);
    }
}

fn parseStbl(gpa: std.mem.Allocator, data: []const u8, box: Box, td: *TrackData) Error!void {
    var offset = box.data_start;
    while (offset < box.end) {
        const child = (try nextBox(data, offset)) orelse break;

        if (eql(child.kind, "stsd")) {
            try parseStsd(data, child, td);
        } else if (eql(child.kind, "stts")) {
            const count = try readU32(data, child.data_start + 4);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const pos = child.data_start + 8 + @as(usize, i) * 8;
                try td.stts.append(gpa, .{
                    .count = try readU32(data, pos),
                    .delta = try readU32(data, pos + 4),
                });
            }
        } else if (eql(child.kind, "stsc")) {
            const count = try readU32(data, child.data_start + 4);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const pos = child.data_start + 8 + @as(usize, i) * 12;
                try td.stsc.append(gpa, .{
                    .first_chunk = try readU32(data, pos),
                    .samples_per_chunk = try readU32(data, pos + 4),
                });
            }
        } else if (eql(child.kind, "stsz")) {
            td.uniform_size = try readU32(data, child.data_start + 4);
            td.sample_count = try readU32(data, child.data_start + 8);
            if (td.uniform_size == 0) {
                var i: u32 = 0;
                while (i < td.sample_count) : (i += 1) {
                    try td.sizes.append(gpa, try readU32(data, child.data_start + 12 + @as(usize, i) * 4));
                }
            }
        } else if (eql(child.kind, "stco")) {
            const count = try readU32(data, child.data_start + 4);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                try td.chunks.append(gpa, try readU32(data, child.data_start + 8 + @as(usize, i) * 4));
            }
        } else if (eql(child.kind, "co64")) {
            const count = try readU32(data, child.data_start + 4);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                try td.chunks.append(gpa, try readU64(data, child.data_start + 8 + @as(usize, i) * 8));
            }
        } else if (eql(child.kind, "stss")) {
            const count = try readU32(data, child.data_start + 4);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                try td.sync.append(gpa, try readU32(data, child.data_start + 8 + @as(usize, i) * 4));
            }
        }

        offset = try moveToNextBox(data, child);
    }
}

fn parseStsd(data: []const u8, box: Box, td: *TrackData) Error!void {
    const entry_count = try readU32(data, box.data_start + 4);
    if (entry_count == 0) return;

    const entry_start = box.data_start + 8;
    if (entry_start + 8 > box.end) return error.Truncated;
    const entry_size = try readU32(data, entry_start);
    td.codec = data[entry_start + 4 ..][0..4].*;

    // VisualSampleEntry has width/height at payload offset 24.
    if (td.width == 0 or td.height == 0) {
        if (entry_size >= 36 and entry_start + 36 <= box.end) {
            td.width = try readU16(data, entry_start + 24);
            td.height = try readU16(data, entry_start + 26);
        }
    }
}

fn buildSamples(gpa: std.mem.Allocator, td: *TrackData) Error![]Sample {
    if (td.sample_count == 0) return gpa.alloc(Sample, 0);
    if (td.stsc.items.len == 0 or td.chunks.items.len == 0) {
        return error.InvalidSampleTable;
    }
    if (td.uniform_size == 0 and td.sizes.items.len != td.sample_count) {
        return error.InvalidSampleTable;
    }

    const samples = try gpa.alloc(Sample, td.sample_count);
    errdefer gpa.free(samples);

    var sample_index: usize = 0;
    var stsc_index: usize = 0;

    for (td.chunks.items, 0..) |chunk_offset, chunk_zero_based| {
        const chunk_number: u32 = @intCast(chunk_zero_based + 1);
        while (stsc_index + 1 < td.stsc.items.len and
            td.stsc.items[stsc_index + 1].first_chunk <= chunk_number)
        {
            stsc_index += 1;
        }
        const per_chunk = td.stsc.items[stsc_index].samples_per_chunk;

        var offset = chunk_offset;
        var in_chunk: u32 = 0;
        while (in_chunk < per_chunk and sample_index < samples.len) : (in_chunk += 1) {
            const size = if (td.uniform_size != 0)
                td.uniform_size
            else
                td.sizes.items[sample_index];
            samples[sample_index] = .{
                .offset = offset,
                .size = size,
                .dts = 0,
                .duration = 0,
                .keyframe = false,
            };
            offset += size;
            sample_index += 1;
        }
    }

    if (sample_index != samples.len) return error.InvalidSampleTable;

    var dts: u64 = 0;
    var timed: usize = 0;
    for (td.stts.items) |entry| {
        var i: u32 = 0;
        while (i < entry.count and timed < samples.len) : (i += 1) {
            samples[timed].dts = dts;
            samples[timed].duration = entry.delta;
            dts += entry.delta;
            timed += 1;
        }
    }
    if (timed != samples.len) return error.InvalidSampleTable;

    if (td.sync.items.len == 0) {
        for (samples) |*sample| sample.keyframe = true;
    } else {
        for (td.sync.items) |number| {
            if (number >= 1 and number <= @as(u32, @intCast(samples.len))) {
                samples[number - 1].keyframe = true;
            }
        }
    }

    return samples;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const fixture_path = "testdata/mp4/tiny.mp4";

fn loadFixture(gpa: std.mem.Allocator) ![]u8 {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().readFileAlloc(
        threaded.io(),
        fixture_path,
        gpa,
        .limited(1 << 20),
    );
}

test "parses the tiny MP4 fixture" {
    const gpa = std.testing.allocator;
    const fixture = try loadFixture(gpa);
    defer gpa.free(fixture);

    var file = try parse(gpa, fixture);
    defer file.deinit();

    try std.testing.expect(file.tracks.len >= 1);
    try std.testing.expectEqual(@as(u32, 1000), file.timescale);
    try std.testing.expectEqual(@as(u64, 1000), file.duration);

    const track = file.tracks[0];
    try std.testing.expect(std.mem.eql(u8, &track.handler, "vide"));
    try std.testing.expect(std.mem.eql(u8, &track.codec, "avc1"));
    try std.testing.expectEqual(@as(u32, 160), track.width);
    try std.testing.expectEqual(@as(u32, 120), track.height);
    try std.testing.expectEqual(@as(usize, 10), track.samples.len);
    try std.testing.expectEqual(@as(u32, 10240), track.timescale);
    try std.testing.expectEqual(@as(u64, 10240), track.duration);

    var keyframes: usize = 0;
    var total_duration: u64 = 0;
    for (track.samples) |sample| {
        try std.testing.expect(sample.size > 0);
        try std.testing.expect(sample.offset + sample.size <= fixture.len);
        total_duration += sample.duration;
        if (sample.keyframe) keyframes += 1;
    }
    try std.testing.expect(keyframes >= 1);
    try std.testing.expectEqual(track.duration, total_duration);
}

test "rejects a truncated file" {
    const gpa = std.testing.allocator;
    const fixture = try loadFixture(gpa);
    defer gpa.free(fixture);
    try std.testing.expectError(error.Truncated, parse(gpa, fixture[0..20]));
}
