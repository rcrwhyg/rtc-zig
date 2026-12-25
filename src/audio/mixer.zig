//! Gain, mixing and clipping for interleaved PCM.
//!
//! Mixing is sample-wise addition in normalized space, followed by the
//! format's clamp. The interesting part is not the addition but knowing when
//! it overloads: `Mix.clipped` counts samples whose sum exceeded full scale
//! before clamping, so a lesson can show the difference between a quiet mix
//! and one that needs attenuation.

const std = @import("std");
const format = @import("format.zig");

pub const Error = error{
    /// The two inputs differ in length.
    LengthMismatch,
};

pub const Mix = struct {
    /// Owned interleaved PCM.
    pcm: []u8,
    /// Samples whose weighted sum was outside [-1, 1].
    clipped: usize,
    /// Largest absolute weighted sum before clamping.
    peak: f64,
};

/// Scales every sample by `gain` and clamps the result.
pub fn applyGain(
    gpa: std.mem.Allocator,
    pcm: []const u8,
    audio_format: format.AudioFormat,
    gain: f64,
) (format.Error || std.mem.Allocator.Error)![]u8 {
    try audio_format.validate();
    _ = try audio_format.framesForBytes(pcm.len);

    const out = try gpa.alloc(u8, pcm.len);
    errdefer gpa.free(out);

    const sample_bytes = audio_format.sample_format.bytes();
    var offset: usize = 0;
    while (offset < pcm.len) : (offset += sample_bytes) {
        const value = audio_format.decodeSample(pcm[offset..][0..sample_bytes]);
        audio_format.encodeSample(value * gain, out[offset..][0..sample_bytes]);
    }
    return out;
}

/// Mixes two equally sized PCM buffers: `a * gain_a + b * gain_b`.
pub fn mix(
    gpa: std.mem.Allocator,
    a: []const u8,
    b: []const u8,
    audio_format: format.AudioFormat,
    gain_a: f64,
    gain_b: f64,
) (Error || format.Error || std.mem.Allocator.Error)!Mix {
    try audio_format.validate();
    if (a.len != b.len) return error.LengthMismatch;
    _ = try audio_format.framesForBytes(a.len);

    const out = try gpa.alloc(u8, a.len);
    errdefer gpa.free(out);

    const sample_bytes = audio_format.sample_format.bytes();
    var offset: usize = 0;
    var clipped: usize = 0;
    var peak: f64 = 0.0;

    while (offset < a.len) : (offset += sample_bytes) {
        const va = audio_format.decodeSample(a[offset..][0..sample_bytes]);
        const vb = audio_format.decodeSample(b[offset..][0..sample_bytes]);
        const sum = va * gain_a + vb * gain_b;
        const magnitude = @abs(sum);
        peak = @max(peak, magnitude);
        if (magnitude > 1.0) clipped += 1;
        audio_format.encodeSample(sum, out[offset..][0..sample_bytes]);
    }

    return .{ .pcm = out, .clipped = clipped, .peak = peak };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn samples16(gpa: std.mem.Allocator, values: []const i16) ![]u8 {
    const bytes = try gpa.alloc(u8, values.len * 2);
    for (values, 0..) |value, index| {
        std.mem.writeInt(i16, bytes[index * 2 ..][0..2], value, .little);
    }
    return bytes;
}

test "mix adds without clipping below full scale" {
    const gpa = std.testing.allocator;
    const audio_format: format.AudioFormat = .{ .channels = 1, .sample_format = .s16 };

    const a = try samples16(gpa, &.{ 16384, -16384 }); // 0.5, -0.5
    defer gpa.free(a);
    const b = try samples16(gpa, &.{ 8192, -8192 }); // 0.25, -0.25
    defer gpa.free(b);

    const result = try mix(gpa, a, b, audio_format, 1.0, 1.0);
    defer gpa.free(result.pcm);

    try std.testing.expectEqual(@as(usize, 0), result.clipped);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), result.peak, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), audio_format.decodeSample(result.pcm[0..2]), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, -0.75), audio_format.decodeSample(result.pcm[2..4]), 1e-4);
}

test "mix reports clipped samples" {
    const gpa = std.testing.allocator;
    const audio_format: format.AudioFormat = .{ .channels = 1, .sample_format = .s16 };

    const a = try samples16(gpa, &.{ 32767, -32768 }); // near +-1
    defer gpa.free(a);
    const b = try samples16(gpa, &.{ 32767, -32768 });
    defer gpa.free(b);

    const result = try mix(gpa, a, b, audio_format, 1.0, 1.0);
    defer gpa.free(result.pcm);

    try std.testing.expectEqual(@as(usize, 2), result.clipped);
    try std.testing.expect(result.peak > 1.99);
    try std.testing.expect(audio_format.decodeSample(result.pcm[0..2]) <= 1.0);
    try std.testing.expect(audio_format.decodeSample(result.pcm[2..4]) >= -1.0);
}

test "gain can overdrive and attenuate" {
    const gpa = std.testing.allocator;
    const audio_format: format.AudioFormat = .{ .channels = 1, .sample_format = .s16 };

    const a = try samples16(gpa, &.{24576}); // 0.75
    defer gpa.free(a);
    const silent = try samples16(gpa, &.{0});
    defer gpa.free(silent);

    const loud = try mix(gpa, a, silent, audio_format, 2.0, 0.0);
    defer gpa.free(loud.pcm);
    try std.testing.expectEqual(@as(usize, 1), loud.clipped);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), loud.peak, 1e-6);

    const quiet = try applyGain(gpa, a, audio_format, 0.5);
    defer gpa.free(quiet);
    try std.testing.expectApproxEqAbs(@as(f64, 0.375), audio_format.decodeSample(quiet[0..2]), 1e-4);
}

test "mismatched lengths are rejected" {
    const gpa = std.testing.allocator;
    const stereo: format.AudioFormat = .{ .channels = 2, .sample_format = .s16 };

    try std.testing.expectError(error.LengthMismatch, mix(gpa, &.{ 0, 0 }, &.{ 0, 0, 0, 0 }, stereo, 1, 1));
    try std.testing.expectError(error.PartialFrame, mix(gpa, &.{0}, &.{0}, stereo, 1, 1));
}
