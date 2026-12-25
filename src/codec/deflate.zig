//! Deflate wrappers over `std.compress.flate`.
//!
//! The standard library exposes the raw DEFLATE engine plus the zlib and gzip
//! containers. This module adds the two things lessons need: a one-shot
//! `compress`/`decompress` API and a small named level/container surface.
//!
//! The compressed bytes are not expected to match zlib byte for byte: DEFLATE
//! allows different block splits and match choices. Compatibility is checked by
//! decompressing zlib/gzip output produced by Python and by round-tripping
//! Zig's output.

const std = @import("std");
const flate = std.compress.flate;

pub const Container = enum {
    raw,
    zlib,
    gzip,

    fn toFlate(self: Container) flate.Container {
        return switch (self) {
            .raw => .raw,
            .zlib => .zlib,
            .gzip => .gzip,
        };
    }

    pub fn headerSize(self: Container) usize {
        return self.toFlate().headerSize();
    }

    pub fn footerSize(self: Container) usize {
        return self.toFlate().footerSize();
    }
};

pub const Level = enum {
    fastest,
    default,
    best,

    fn toOptions(self: Level) flate.Compress.Options {
        return switch (self) {
            .fastest => .fastest,
            .default => .default,
            .best => .best,
        };
    }
};

/// Compresses `input` with the requested container and level.
/// The caller owns the returned slice.
pub fn compress(
    gpa: std.mem.Allocator,
    input: []const u8,
    container: Container,
    level: Level,
) ![]u8 {
    var output = try std.Io.Writer.Allocating.initCapacity(gpa, 64 * 1024);
    errdefer output.deinit();

    var window: [flate.max_window_len]u8 = undefined;
    var compressor = try flate.Compress.init(
        &output.writer,
        &window,
        container.toFlate(),
        level.toOptions(),
    );
    try compressor.writer.writeAll(input);
    try compressor.finish();

    return output.toOwnedSlice();
}

/// Decompresses `input` from the requested container.
/// The caller owns the returned slice.
pub fn decompress(
    gpa: std.mem.Allocator,
    input: []const u8,
    container: Container,
) ![]u8 {
    var source: std.Io.Reader = .fixed(input);
    var output = try std.Io.Writer.Allocating.initCapacity(gpa, 64 * 1024);
    errdefer output.deinit();

    var decompressor = flate.Decompress.init(&source, container.toFlate(), &.{});
    _ = decompressor.reader.streamRemaining(&output.writer) catch |err| {
        if (decompressor.err) |detail| return detail;
        return err;
    };

    return output.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn loadFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, gpa, .limited(1 << 20));
}

test "round trips every container and level" {
    const gpa = std.testing.allocator;

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    var line: [128]u8 = undefined;
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const text = try std.fmt.bufPrint(
            &line,
            "line {d}: the quick brown fox jumps over the lazy dog; deflate should find this repeat.\n",
            .{i},
        );
        try input.appendSlice(gpa, text);
    }

    for ([_]Container{ .raw, .zlib, .gzip }) |container| {
        for ([_]Level{ .fastest, .default, .best }) |level| {
            const compressed = try compress(gpa, input.items, container, level);
            defer gpa.free(compressed);

            try std.testing.expect(compressed.len > 0);
            try std.testing.expect(compressed.len < input.items.len);

            const restored = try decompress(gpa, compressed, container);
            defer gpa.free(restored);
            try std.testing.expectEqualSlices(u8, input.items, restored);
        }
    }
}

test "container headers are recognizable" {
    const gpa = std.testing.allocator;
    const input = "hello, deflate!";

    const zlib = try compress(gpa, input, .zlib, .default);
    defer gpa.free(zlib);
    try std.testing.expectEqual(@as(u8, 0x78), zlib[0]);
    try std.testing.expectEqual(@as(u8, 0x9c), zlib[1]);

    const gzip = try compress(gpa, input, .gzip, .default);
    defer gpa.free(gzip);
    try std.testing.expectEqual(@as(u8, 0x1f), gzip[0]);
    try std.testing.expectEqual(@as(u8, 0x8b), gzip[1]);

    const raw = try compress(gpa, input, .raw, .default);
    defer gpa.free(raw);
    try std.testing.expect(raw.len > 0);
}

test "decompresses Python zlib and gzip output" {
    const gpa = std.testing.allocator;
    const plain = try loadFile(gpa, "testdata/deflate/plain.txt");
    defer gpa.free(plain);

    const zlib_data = try loadFile(gpa, "testdata/deflate/python_zlib.bin");
    defer gpa.free(zlib_data);
    const zlib_restored = try decompress(gpa, zlib_data, .zlib);
    defer gpa.free(zlib_restored);
    try std.testing.expectEqualSlices(u8, plain, zlib_restored);

    const gzip_data = try loadFile(gpa, "testdata/deflate/python_gzip.gz");
    defer gpa.free(gzip_data);
    const gzip_restored = try decompress(gpa, gzip_data, .gzip);
    defer gpa.free(gzip_restored);
    try std.testing.expectEqualSlices(u8, plain, gzip_restored);
}

test "corrupt input is rejected" {
    const gpa = std.testing.allocator;
    const garbage = [_]u8{ 0xde, 0xad, 0xbe, 0xef, 0x00, 0x01, 0x02 };
    try std.testing.expectError(
        error.BadZlibHeader,
        decompress(gpa, &garbage, .zlib),
    );
}
