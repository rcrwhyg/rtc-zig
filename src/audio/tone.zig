//! Sine-wave PCM generation.
//!
//! Used by the WAV lesson so it has a deterministic sample to read and write
//! without shipping a binary fixture. Every channel gets the same waveform.

const std = @import("std");
const format = @import("format.zig");

pub const Error = error{
    UnsupportedFormat,
    AmplitudeOutOfRange,
};

/// Generates `frames` interleaved samples of `frequency_hz`.
///
/// `amplitude` is the peak in [0, 1]. Integer formats scale it to their range,
/// `f32` keeps it as-is. Only `s16` and `f32` are implemented.
pub fn generate(
    gpa: std.mem.Allocator,
    audio_format: format.AudioFormat,
    frames: usize,
    frequency_hz: f64,
    amplitude: f64,
) (Error || format.Error || std.mem.Allocator.Error)![]u8 {
    try audio_format.validate();
    if (amplitude < 0.0 or amplitude > 1.0) return error.AmplitudeOutOfRange;
    if (audio_format.sample_format != .s16 and audio_format.sample_format != .f32) {
        return error.UnsupportedFormat;
    }

    const stride = audio_format.bytesPerFrame();
    const bytes = try gpa.alloc(u8, frames * stride);
    errdefer gpa.free(bytes);

    const sample_bytes = audio_format.sample_format.bytes();
    const channel_count: usize = audio_format.channels;
    const rate: f64 = @floatFromInt(audio_format.sample_rate);
    const two_pi = 2.0 * std.math.pi;

    var frame: usize = 0;
    while (frame < frames) : (frame += 1) {
        const seconds = @as(f64, @floatFromInt(frame)) / rate;
        const value = @sin(two_pi * frequency_hz * seconds) * amplitude;

        var channel: usize = 0;
        while (channel < channel_count) : (channel += 1) {
            const offset = frame * stride + channel * sample_bytes;
            switch (audio_format.sample_format) {
                .s16 => {
                    const scaled = @max(-32768.0, @min(32767.0, value * 32767.0));
                    const sample: i16 = @intFromFloat(scaled);
                    std.mem.writeInt(i16, bytes[offset..][0..2], sample, .little);
                },
                .f32 => {
                    const sample: f32 = @floatCast(value);
                    std.mem.writeInt(u32, bytes[offset..][0..4], @bitCast(sample), .little);
                },
                else => unreachable,
            }
        }
    }

    return bytes;
}

/// Endless sine source for render callbacks. Keeps a phase accumulator so
/// successive buffers have no discontinuity.
pub const StreamTone = struct {
    phase: f64 = 0.0,
    step: f64,
    amplitude: f64,
    channels: usize,

    pub fn init(sample_rate: u32, channels: usize, frequency_hz: f64, amplitude: f64) StreamTone {
        const step = if (sample_rate == 0)
            0.0
        else
            2.0 * std.math.pi * frequency_hz / @as(f64, @floatFromInt(sample_rate));
        return .{ .step = step, .amplitude = amplitude, .channels = channels };
    }

    /// Fills interleaved float32. A trailing partial frame is left untouched.
    pub fn fillF32(self: *StreamTone, samples: []f32) void {
        if (self.channels == 0) return;
        const two_pi = 2.0 * std.math.pi;
        var index: usize = 0;
        while (index + self.channels <= samples.len) : (index += self.channels) {
            const value: f32 = @floatCast(@sin(self.phase) * self.amplitude);
            var channel: usize = 0;
            while (channel < self.channels) : (channel += 1) {
                samples[index + channel] = value;
            }
            self.phase += self.step;
            if (self.phase >= two_pi) self.phase -= two_pi;
        }
    }
};

test "streaming sine matches a generated buffer across callbacks" {
    const gpa = std.testing.allocator;
    const audio_format: format.AudioFormat = .{
        .sample_rate = 48_000,
        .channels = 2,
        .sample_format = .f32,
    };

    const expected = try generate(gpa, audio_format, 256, 440.0, 0.25);
    defer gpa.free(expected);

    var source = StreamTone.init(48_000, 2, 440.0, 0.25);
    var actual: [256 * 2]f32 = undefined;
    // Split in the middle of a frame boundary: phase must carry over.
    source.fillF32(actual[0 .. 100 * 2]);
    source.fillF32(actual[100 * 2 ..]);

    var index: usize = 0;
    while (index < 256 * 2) : (index += 1) {
        const value = audio_format.decodeSample(expected[index * 4 ..][0..4]);
        try std.testing.expectApproxEqAbs(@as(f64, value), @as(f64, actual[index]), 1e-6);
    }
}

// A zero channel count is a no-op instead of a division by zero.
test "streaming sine ignores an empty channel layout" {
    var source = StreamTone.init(48_000, 0, 440.0, 0.5);
    var samples: [8]f32 = @splat(0.0);
    source.fillF32(&samples);
    for (samples) |value| try std.testing.expectEqual(@as(f32, 0.0), value);
}

test "sine wave has the expected length, peak and zero crossings" {
    const gpa = std.testing.allocator;
    const audio_format: format.AudioFormat = .{
        .sample_rate = 48_000,
        .channels = 1,
        .sample_format = .s16,
    };

    const pcm = try generate(gpa, audio_format, 48_000, 1000.0, 0.5);
    defer gpa.free(pcm);

    try std.testing.expectEqual(@as(usize, 96_000), pcm.len);

    var peak: f64 = 0.0;
    var crossings: usize = 0;
    var previous_positive = false;
    var index: usize = 0;
    while (index < 48_000) : (index += 1) {
        const value = audio_format.decodeSample(pcm[index * 2 ..][0..2]);
        peak = @max(peak, @abs(value));
        const positive = value >= 0.0;
        if (index > 0 and positive != previous_positive) crossings += 1;
        previous_positive = positive;
    }

    try std.testing.expectApproxEqAbs(@as(f64, 0.5), peak, 0.001);
    // Two crossings per cycle, 1000 cycles in one second.
    try std.testing.expect(crossings >= 1998 and crossings <= 2002);
}

test "f32 samples and channel duplication" {
    const gpa = std.testing.allocator;
    const audio_format: format.AudioFormat = .{
        .sample_rate = 8_000,
        .channels = 2,
        .sample_format = .f32,
    };
    const pcm = try generate(gpa, audio_format, 4, 1000.0, 0.25);
    defer gpa.free(pcm);

    try std.testing.expectEqual(@as(usize, 4 * 8), pcm.len);
    const left = audio_format.decodeSample(pcm[0..4]);
    const right = audio_format.decodeSample(pcm[4..8]);
    try std.testing.expectEqual(left, right);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), left, 1e-9);
}

test "invalid parameters are rejected" {
    const gpa = std.testing.allocator;
    const audio_format: format.AudioFormat = .{ .channels = 1, .sample_format = .s16 };
    try std.testing.expectError(error.AmplitudeOutOfRange, generate(gpa, audio_format, 10, 440.0, 1.5));
    try std.testing.expectError(
        error.UnsupportedFormat,
        generate(gpa, .{ .channels = 1, .sample_format = .u8 }, 10, 440.0, 0.5),
    );
}
