//! PCM sample formats and audio frame geometry.
//!
//! Provenance: toc-topic (4.1 digitized audio) + project-original. The
//! reference repository has no shared audio module, so this is a small,
//! explicit project model.
//!
//! Everything here is **interleaved** (`L0 R0 L1 R1 ...`), which is what WAV
//! and device callbacks use. Planar layouts belong to codec-specific paths and
//! are not represented yet.

const std = @import("std");
const time = @import("../common/time.zig");

/// How one sample is stored.
pub const SampleFormat = enum(u8) {
    /// Unsigned 8-bit, 128 is silence.
    u8,
    /// Signed 16-bit little-endian.
    s16,
    /// Signed 24-bit little-endian, packed in three bytes.
    s24,
    /// Signed 32-bit little-endian.
    s32,
    /// IEEE 754 binary32, normalized to [-1, 1].
    f32,

    pub fn bytes(self: SampleFormat) usize {
        return switch (self) {
            .u8 => 1,
            .s16 => 2,
            .s24 => 3,
            .s32, .f32 => 4,
        };
    }

    pub fn bits(self: SampleFormat) u16 {
        return @intCast(self.bytes() * 8);
    }

    pub fn isFloat(self: SampleFormat) bool {
        return self == .f32;
    }
};

pub const Error = error{
    /// Sample rate or channel count is zero.
    EmptyFormat,
    /// The byte count is not a whole number of frames.
    PartialFrame,
};

/// Sample rate, channel count and sample representation. Interleaved.
pub const AudioFormat = struct {
    sample_rate: u32 = 48_000,
    channels: u16 = 2,
    sample_format: SampleFormat = .s16,

    pub fn bytesPerFrame(self: AudioFormat) usize {
        return self.sample_format.bytes() * self.channels;
    }

    pub fn bytesPerSecond(self: AudioFormat) usize {
        return @as(usize, self.sample_rate) * self.bytesPerFrame();
    }

    pub fn validate(self: AudioFormat) Error!void {
        if (self.sample_rate == 0 or self.channels == 0) return error.EmptyFormat;
    }

    /// Bytes for `frames` whole frames.
    pub fn bytesForFrames(self: AudioFormat, frames: usize) usize {
        return frames * self.bytesPerFrame();
    }

    /// Whole frames in `bytes`; rejects a trailing partial frame.
    pub fn framesForBytes(self: AudioFormat, bytes: usize) Error!usize {
        const stride = self.bytesPerFrame();
        if (stride == 0 or bytes % stride != 0) return error.PartialFrame;
        return bytes / stride;
    }

    pub fn durationForFrames(self: AudioFormat, frames: usize) time.Duration {
        if (self.sample_rate == 0) return .zero;
        const nanoseconds = @divTrunc(
            @as(i128, @intCast(frames)) * std.time.ns_per_s,
            @as(i128, @intCast(self.sample_rate)),
        );
        return .fromNanoseconds(@intCast(nanoseconds));
    }

    /// Frames that fit in `milliseconds`, rounded down.
    pub fn framesForMilliseconds(self: AudioFormat, milliseconds: u32) usize {
        return @as(usize, self.sample_rate) * milliseconds / 1000;
    }

    /// Decodes one sample to a normalized `f64` in [-1, 1].
    ///
    /// `bytes` must contain at least `sample_format.bytes()` bytes; the caller
    /// is responsible for bounds, because this is the inner loop of scanners.
    pub fn decodeSample(self: AudioFormat, bytes: []const u8) f64 {
        return switch (self.sample_format) {
            .u8 => (@as(f64, @floatFromInt(bytes[0])) - 128.0) / 128.0,
            .s16 => @as(f64, @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little))) / 32768.0,
            .s24 => blk: {
                const raw = @as(u32, bytes[0]) |
                    (@as(u32, bytes[1]) << 8) |
                    (@as(u32, bytes[2]) << 16);
                const signed: i32 = @bitCast(raw << 8);
                break :blk @as(f64, @floatFromInt(signed >> 8)) / 8_388_608.0;
            },
            .s32 => @as(f64, @floatFromInt(std.mem.readInt(i32, bytes[0..4], .little))) / 2_147_483_648.0,
            .f32 => @as(f64, @floatCast(@as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little))))),
        };
    }

    /// Encodes a normalized sample, clamping to the representable range.
    ///
    /// `bytes` must have room for `sample_format.bytes()` bytes.
    pub fn encodeSample(self: AudioFormat, value: f64, bytes: []u8) void {
        switch (self.sample_format) {
            .u8 => {
                const scaled = @round(value * 128.0 + 128.0);
                const clamped = @max(0.0, @min(255.0, scaled));
                bytes[0] = @intFromFloat(clamped);
            },
            .s16 => {
                const scaled = @round(value * 32768.0);
                const clamped = @max(-32768.0, @min(32767.0, scaled));
                std.mem.writeInt(i16, bytes[0..2], @intFromFloat(clamped), .little);
            },
            .s24 => {
                const scaled = @round(value * 8_388_608.0);
                const clamped: i32 = @intFromFloat(@max(-8_388_608.0, @min(8_388_607.0, scaled)));
                const raw: u32 = @bitCast(clamped);
                bytes[0] = @intCast(raw & 0xFF);
                bytes[1] = @intCast((raw >> 8) & 0xFF);
                bytes[2] = @intCast((raw >> 16) & 0xFF);
            },
            .s32 => {
                const scaled = @round(value * 2_147_483_648.0);
                const clamped = @max(-2_147_483_648.0, @min(2_147_483_647.0, scaled));
                std.mem.writeInt(i32, bytes[0..4], @intFromFloat(clamped), .little);
            },
            .f32 => {
                const limited = @max(-1.0, @min(1.0, value));
                const sample: f32 = @floatCast(limited);
                std.mem.writeInt(u32, bytes[0..4], @bitCast(sample), .little);
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "frame geometry for common formats" {
    const stereo_s16: AudioFormat = .{ .sample_rate = 48_000, .channels = 2, .sample_format = .s16 };
    try std.testing.expectEqual(@as(usize, 4), stereo_s16.bytesPerFrame());
    try std.testing.expectEqual(@as(usize, 192_000), stereo_s16.bytesPerSecond());
    try std.testing.expectEqual(@as(usize, 480), stereo_s16.framesForMilliseconds(10));
    try std.testing.expectEqual(@as(usize, 1920), stereo_s16.bytesForFrames(480));
    try std.testing.expectEqual(@as(i96, 10_000_000), stereo_s16.durationForFrames(480).nanoseconds);

    const mono_u8: AudioFormat = .{ .channels = 1, .sample_format = .u8 };
    try std.testing.expectEqual(@as(usize, 1), mono_u8.bytesPerFrame());

    const mono_s24: AudioFormat = .{ .channels = 1, .sample_format = .s24 };
    try std.testing.expectEqual(@as(usize, 3), mono_s24.bytesPerFrame());
}

test "partial frames and empty formats are rejected" {
    const format: AudioFormat = .{ .channels = 2, .sample_format = .s16 };
    try std.testing.expectError(error.PartialFrame, format.framesForBytes(7));
    try std.testing.expectError(error.EmptyFormat, (AudioFormat{ .sample_rate = 0 }).validate());
    try std.testing.expectError(error.EmptyFormat, (AudioFormat{ .channels = 0 }).validate());
}

test "decodeSample covers every format" {
    const fmt_s16: AudioFormat = .{ .sample_format = .s16 };
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), fmt_s16.decodeSample(&.{ 0x00, 0x40 }), 1e-9); // 16384
    try std.testing.expectApproxEqAbs(@as(f64, -1.0), fmt_s16.decodeSample(&.{ 0x00, 0x80 }), 1e-9); // -32768

    const fmt_u8: AudioFormat = .{ .sample_format = .u8 };
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), fmt_u8.decodeSample(&.{128}), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -1.0), fmt_u8.decodeSample(&.{0}), 1e-9);

    const fmt_s24: AudioFormat = .{ .sample_format = .s24 };
    // Full-scale positive is 0x7FFFFF, one step below +1.0.
    try std.testing.expectApproxEqAbs(
        @as(f64, 8_388_607.0 / 8_388_608.0),
        fmt_s24.decodeSample(&.{ 0xFF, 0xFF, 0x7F }),
        1e-9,
    );
    try std.testing.expectApproxEqAbs(@as(f64, -1.0), fmt_s24.decodeSample(&.{ 0x00, 0x00, 0x80 }), 1e-9);

    const fmt_f32: AudioFormat = .{ .sample_format = .f32 };
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, @bitCast(@as(f32, -0.25)), .little);
    try std.testing.expectApproxEqAbs(@as(f64, -0.25), fmt_f32.decodeSample(&bytes), 1e-9);
}

test "encodeSample round trips and clamps" {
    inline for ([_]SampleFormat{ .u8, .s16, .s24, .s32, .f32 }) |sample_format| {
        const audio_format: AudioFormat = .{ .sample_format = sample_format, .channels = 1 };
        var bytes: [4]u8 = @splat(0);
        const slice = bytes[0..sample_format.bytes()];

        for ([_]f64{ 0.0, 0.25, -0.25, 0.5, -0.5 }) |value| {
            audio_format.encodeSample(value, slice);
            try std.testing.expectApproxEqAbs(value, audio_format.decodeSample(slice), 2e-3);
        }

        // Out-of-range input is clamped, not wrapped.
        audio_format.encodeSample(2.0, slice);
        try std.testing.expect(audio_format.decodeSample(slice) <= 1.0);
        audio_format.encodeSample(-2.0, slice);
        try std.testing.expect(audio_format.decodeSample(slice) >= -1.0);
    }
}
