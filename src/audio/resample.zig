//! Linear-interpolation resampling for interleaved PCM.
//!
//! Reference: the book's chapter 5 resampling section. Linear interpolation is
//! the simplest useful method: it is cheap, has no precomputed filter, and its
//! main flaw (high-frequency roll-off) is easy to demonstrate.
//!
//! Only the sample rate changes. Sample format and channel count stay the
//! same, so the output has the same layout and can be written to WAV or fed to
//! a mixer without another conversion.

const std = @import("std");
const format = @import("format.zig");

pub const Error = error{
    /// Destination rate is zero.
    UnsupportedRate,
};

/// Resamples `src` from `src_format.sample_rate` to `dst_rate`.
///
/// The output length is rounded to the nearest whole frame. For 48 kHz to
/// 16 kHz this is exact: 48,000 frames become 16,000.
pub fn resampleLinear(
    gpa: std.mem.Allocator,
    src: []const u8,
    src_format: format.AudioFormat,
    dst_rate: u32,
) (Error || format.Error || std.mem.Allocator.Error)![]u8 {
    try src_format.validate();
    if (dst_rate == 0) return error.UnsupportedRate;

    const src_frames = try src_format.framesForBytes(src.len);
    if (src_frames == 0) return gpa.alloc(u8, 0);

    const src_rate = src_format.sample_rate;
    const scaled = @as(u128, src_frames) * dst_rate + src_rate / 2;
    const rounded: usize = @intCast(scaled / src_rate);
    // One source frame must not disappear just because the ratio is small.
    const dst_frames = @max(rounded, 1);

    const stride = src_format.bytesPerFrame();
    const sample_bytes = src_format.sample_format.bytes();
    const channels: usize = src_format.channels;

    const dst = try gpa.alloc(u8, dst_frames * stride);
    errdefer gpa.free(dst);

    const ratio = @as(f64, @floatFromInt(src_rate)) / @as(f64, @floatFromInt(dst_rate));
    const max_src_index = src_frames - 1;

    var frame: usize = 0;
    while (frame < dst_frames) : (frame += 1) {
        const position = @as(f64, @floatFromInt(frame)) * ratio;
        const base_float = @floor(position);
        const base: usize = @intFromFloat(base_float);
        const fraction = position - base_float;
        const next = @min(base + 1, max_src_index);

        var channel: usize = 0;
        while (channel < channels) : (channel += 1) {
            const offset = base * stride + channel * sample_bytes;
            const next_offset = next * stride + channel * sample_bytes;
            const a = src_format.decodeSample(src[offset..][0..sample_bytes]);
            const b = src_format.decodeSample(src[next_offset..][0..sample_bytes]);
            const value = a + (b - a) * fraction;
            const out_offset = frame * stride + channel * sample_bytes;
            src_format.encodeSample(value, dst[out_offset..][0..sample_bytes]);
        }
    }

    return dst;
}

test "48k to 16k keeps length, peak and frequency" {
    const gpa = std.testing.allocator;
    const tone = @import("tone.zig");

    const source_format: format.AudioFormat = .{
        .sample_rate = 48_000,
        .channels = 1,
        .sample_format = .s16,
    };
    const pcm = try tone.generate(gpa, source_format, 48_000, 1000.0, 0.5);
    defer gpa.free(pcm);

    const resampled = try resampleLinear(gpa, pcm, source_format, 16_000);
    defer gpa.free(resampled);

    try std.testing.expectEqual(@as(usize, 16_000 * 2), resampled.len);

    var peak: f64 = 0.0;
    var crossings: usize = 0;
    var previous_positive = false;
    var index: usize = 0;
    while (index < 16_000) : (index += 1) {
        const value = source_format.decodeSample(resampled[index * 2 ..][0..2]);
        peak = @max(peak, @abs(value));
        const positive = value >= 0.0;
        if (index > 0 and positive != previous_positive) crossings += 1;
        previous_positive = positive;
    }

    try std.testing.expectApproxEqAbs(@as(f64, 0.5), peak, 0.01);
    try std.testing.expect(crossings >= 1990 and crossings <= 2010);
}

test "stereo channels stay independent" {
    const gpa = std.testing.allocator;
    const audio_format: format.AudioFormat = .{
        .sample_rate = 8_000,
        .channels = 2,
        .sample_format = .f32,
    };

    // Two frames: (L=0.25, R=-0.25), (L=0.5, R=-0.5).
    var source: [16]u8 = @splat(0);
    audio_format.encodeSample(0.25, source[0..4]);
    audio_format.encodeSample(-0.25, source[4..8]);
    audio_format.encodeSample(0.5, source[8..12]);
    audio_format.encodeSample(-0.5, source[12..16]);

    const resampled = try resampleLinear(gpa, &source, audio_format, 16_000);
    defer gpa.free(resampled);

    try std.testing.expectEqual(@as(usize, 4 * 8), resampled.len);
    var frame: usize = 0;
    while (frame < 4) : (frame += 1) {
        const left = audio_format.decodeSample(resampled[frame * 8 ..][0..4]);
        const right = audio_format.decodeSample(resampled[frame * 8 + 4 ..][0..4]);
        try std.testing.expectApproxEqAbs(left, -right, 1e-6);
    }
}

test "zero rate is rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.UnsupportedRate,
        resampleLinear(gpa, &.{}, .{ .channels = 1, .sample_format = .s16 }, 0),
    );
}
