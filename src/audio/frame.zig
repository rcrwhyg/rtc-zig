//! Owned interleaved PCM frame buffer.
//!
//! Mirrors `video/frame.zig`: one owner, explicit deinit, moves by value. The
//! storage always holds a whole number of frames.

const std = @import("std");
const format = @import("format.zig");
const time = @import("../common/time.zig");

pub const Error = error{
    /// The source length is not a whole number of frames.
    PartialFrame,
};

/// A block of interleaved samples plus its format and timestamp.
pub const Frame = struct {
    gpa: std.mem.Allocator,
    format: format.AudioFormat,
    storage: []u8,
    pts: time.Timestamp = .zero,

    pub fn initBlank(
        gpa: std.mem.Allocator,
        audio_format: format.AudioFormat,
        frames: usize,
    ) (format.Error || std.mem.Allocator.Error)!Frame {
        try audio_format.validate();
        const storage = try gpa.alloc(u8, audio_format.bytesForFrames(frames));
        @memset(storage, 0);
        return .{ .gpa = gpa, .format = audio_format, .storage = storage };
    }

    /// Copies `source`, which must contain whole frames.
    pub fn initCopy(
        gpa: std.mem.Allocator,
        audio_format: format.AudioFormat,
        source: []const u8,
    ) (format.Error || std.mem.Allocator.Error)!Frame {
        try audio_format.validate();
        _ = try audio_format.framesForBytes(source.len);
        const storage = try gpa.alloc(u8, source.len);
        @memcpy(storage, source);
        return .{ .gpa = gpa, .format = audio_format, .storage = storage };
    }

    pub fn deinit(self: *Frame) void {
        self.gpa.free(self.storage);
        self.* = undefined;
    }

    pub fn frameCount(self: *const Frame) usize {
        return self.format.framesForBytes(self.storage.len) catch 0;
    }

    pub fn bytes(self: *const Frame) []const u8 {
        return self.storage;
    }

    pub fn bytesMut(self: *Frame) []u8 {
        return self.storage;
    }

    pub fn duration(self: *const Frame) time.Duration {
        return self.format.durationForFrames(self.frameCount());
    }

    /// Deep copy, including the timestamp.
    pub fn copy(self: *const Frame) (format.Error || std.mem.Allocator.Error)!Frame {
        var result = try initCopy(self.gpa, self.format, self.storage);
        result.pts = self.pts;
        return result;
    }

    /// Sample `channel` of `frame`, normalized to [-1, 1].
    pub fn sampleAt(self: *const Frame, frame: usize, channel: u16) f64 {
        const stride = self.format.bytesPerFrame();
        const sample_bytes = self.format.sample_format.bytes();
        const offset = frame * stride + @as(usize, channel) * sample_bytes;
        return self.format.decodeSample(self.storage[offset..][0..sample_bytes]);
    }
};

test "blank stereo frame geometry" {
    const gpa = std.testing.allocator;
    var frame = try Frame.initBlank(gpa, .{ .sample_rate = 48_000, .channels = 2, .sample_format = .s16 }, 480);
    defer frame.deinit();

    try std.testing.expectEqual(@as(usize, 1920), frame.bytes().len);
    try std.testing.expectEqual(@as(usize, 480), frame.frameCount());
    try std.testing.expectEqual(@as(i96, 10_000_000), frame.duration().nanoseconds);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), frame.sampleAt(0, 1), 1e-9);
}

test "copies are independent and keep the timestamp" {
    const gpa = std.testing.allocator;
    const mono: format.AudioFormat = .{ .channels = 1, .sample_format = .s16 };

    var original = try Frame.initBlank(gpa, mono, 2);
    defer original.deinit();
    std.mem.writeInt(i16, original.bytesMut()[0..2], 1000, .little);
    original.pts = time.Timestamp.fromNanoseconds(123);

    var clone = try original.copy();
    defer clone.deinit();
    try std.testing.expectEqual(@as(i96, 123), clone.pts.nanoseconds);
    try std.testing.expectEqual(@as(i16, 1000), std.mem.readInt(i16, clone.bytes()[0..2], .little));

    std.mem.writeInt(i16, clone.bytesMut()[0..2], -1000, .little);
    try std.testing.expectEqual(@as(i16, 1000), std.mem.readInt(i16, original.bytes()[0..2], .little));
}

test "partial frames are rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.PartialFrame,
        Frame.initCopy(gpa, .{ .channels = 2, .sample_format = .s16 }, &.{ 1, 2, 3 }),
    );
}
