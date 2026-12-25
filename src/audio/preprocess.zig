//! Simple AGC and VAD for interleaved PCM.
//!
//! Provenance: toc-topic (4.4.2 AGC and 4.4.4 VAD) + project-original.
//! These are teaching implementations, not broadcast-quality DSP:
//!
//!   * AGC is a block RMS tracker with attack/release smoothing and a gain
//!     ramp inside each block, so gain changes do not produce hard steps.
//!   * VAD combines an RMS threshold with a zero-crossing-rate window and a
//!     hangover, so a short pause does not immediately end speech.
//!
//! Both work in normalized space through `AudioFormat.decodeSample`, so the
//! caller can choose u8/s16/s24/s32/f32.

const std = @import("std");
const format = @import("format.zig");

pub const AgcOptions = struct {
    /// Target block RMS in [0, 1].
    target_rms: f64 = 0.1,
    /// How quickly gain moves down toward the target (0..1 per block).
    attack: f64 = 0.3,
    /// How quickly gain moves up toward the target (0..1 per block).
    release: f64 = 0.1,
    min_gain: f64 = 0.25,
    max_gain: f64 = 8.0,
};

pub const AgcBlock = struct {
    rms_in: f64,
    rms_out: f64,
    /// Gain at the end of the block.
    gain: f64,
    /// Samples whose scaled value exceeded [-1, 1].
    clipped: usize,
};

pub const Agc = struct {
    options: AgcOptions,
    gain: f64 = 1.0,

    pub fn init(options: AgcOptions) Agc {
        return .{ .options = options, .gain = 1.0 };
    }

    /// Scales `pcm` in place, ramping from the previous gain to the new one.
    pub fn processInPlace(self: *Agc, pcm: []u8, audio_format: format.AudioFormat) AgcBlock {
        const sample_bytes = audio_format.sample_format.bytes();
        const samples = pcm.len / sample_bytes;
        if (samples == 0) {
            return .{ .rms_in = 0.0, .rms_out = 0.0, .gain = self.gain, .clipped = 0 };
        }

        var sum_in: f64 = 0.0;
        var peak_in: f64 = 0.0;
        var offset: usize = 0;
        while (offset + sample_bytes <= pcm.len) : (offset += sample_bytes) {
            const value = audio_format.decodeSample(pcm[offset..][0..sample_bytes]);
            sum_in += value * value;
            peak_in = @max(peak_in, @abs(value));
        }
        const rms_in = @sqrt(sum_in / @as(f64, @floatFromInt(samples)));

        const desired = @max(
            self.options.min_gain,
            @min(
                self.options.max_gain,
                self.options.target_rms / @max(rms_in, 1e-9),
            ),
        );
        const coefficient = if (desired < self.gain) self.options.attack else self.options.release;
        const proposed = self.gain + (desired - self.gain) * coefficient;

        // Block-level safety limiter: never let the gain exceed what keeps this
        // block's peak at full scale. Without it, a quiet->loud transition
        // clips for most of the first block while the gain is still high.
        const ceiling = 1.0 / @max(peak_in, 1e-9);
        const start_gain = @min(self.gain, ceiling);
        const end_gain = @min(proposed, ceiling);

        var sum_out: f64 = 0.0;
        var clipped: usize = 0;
        offset = 0;
        var index: usize = 0;
        const last = if (samples > 1) @as(f64, @floatFromInt(samples - 1)) else 1.0;
        while (offset + sample_bytes <= pcm.len) : ({
            offset += sample_bytes;
            index += 1;
        }) {
            const fraction = @as(f64, @floatFromInt(index)) / last;
            const gain = start_gain + (end_gain - start_gain) * fraction;
            const value = audio_format.decodeSample(pcm[offset..][0..sample_bytes]);
            const scaled = value * gain;
            if (@abs(scaled) > 1.0) clipped += 1;
            audio_format.encodeSample(scaled, pcm[offset..][0..sample_bytes]);
            sum_out += scaled * scaled;
        }

        self.gain = end_gain;
        return .{
            .rms_in = rms_in,
            .rms_out = @sqrt(sum_out / @as(f64, @floatFromInt(samples))),
            .gain = end_gain,
            .clipped = clipped,
        };
    }
};

pub const VadOptions = struct {
    /// Minimum block RMS to be considered active.
    energy_threshold: f64 = 0.01,
    /// Accept zero-crossing rates in [min, max]. A pure tone has a low rate;
    /// noise has a high one. The defaults accept both.
    zcr_min: f64 = 0.0,
    zcr_max: f64 = 1.0,
    /// Blocks kept active after the last above-threshold block.
    hangover_blocks: u32 = 2,
};

pub const VadResult = struct {
    rms: f64,
    /// Sign changes per interleaved sample interval, computed on channel 0.
    zcr: f64,
    speech: bool,
    /// Remaining hangover blocks.
    hangover: u32,
};

pub const Vad = struct {
    options: VadOptions,
    hangover: u32 = 0,

    pub fn init(options: VadOptions) Vad {
        return .{ .options = options };
    }

    pub fn process(self: *Vad, pcm: []const u8, audio_format: format.AudioFormat) VadResult {
        const sample_bytes = audio_format.sample_format.bytes();
        const samples = pcm.len / sample_bytes;
        if (samples == 0 or audio_format.channels == 0) {
            return .{ .rms = 0.0, .zcr = 0.0, .speech = false, .hangover = self.hangover };
        }

        var sum: f64 = 0.0;
        var offset: usize = 0;
        while (offset + sample_bytes <= pcm.len) : (offset += sample_bytes) {
            const value = audio_format.decodeSample(pcm[offset..][0..sample_bytes]);
            sum += value * value;
        }
        const rms = @sqrt(sum / @as(f64, @floatFromInt(samples)));

        const channels: usize = audio_format.channels;
        const stride = audio_format.bytesPerFrame();
        const frames = samples / channels;
        var crossings: usize = 0;
        var previous_positive = false;
        var frame: usize = 0;
        while (frame < frames) : (frame += 1) {
            const start = frame * stride;
            const value = audio_format.decodeSample(pcm[start..][0..sample_bytes]);
            const positive = value >= 0.0;
            if (frame > 0 and positive != previous_positive) crossings += 1;
            previous_positive = positive;
        }
        const zcr = if (frames > 1)
            @as(f64, @floatFromInt(crossings)) / @as(f64, @floatFromInt(frames - 1))
        else
            0.0;

        const above = rms >= self.options.energy_threshold and
            zcr >= self.options.zcr_min and zcr <= self.options.zcr_max;

        var speech = false;
        if (above) {
            self.hangover = self.options.hangover_blocks;
            speech = true;
        } else if (self.hangover > 0) {
            self.hangover -= 1;
            speech = true;
        }

        return .{ .rms = rms, .zcr = zcr, .speech = speech, .hangover = self.hangover };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const mono_s16: format.AudioFormat = .{ .sample_rate = 48_000, .channels = 1, .sample_format = .s16 };

fn blockRms(pcm: []const u8, audio_format: format.AudioFormat) f64 {
    const sample_bytes = audio_format.sample_format.bytes();
    var sum: f64 = 0.0;
    var count: usize = 0;
    var offset: usize = 0;
    while (offset + sample_bytes <= pcm.len) : (offset += sample_bytes) {
        const value = audio_format.decodeSample(pcm[offset..][0..sample_bytes]);
        sum += value * value;
        count += 1;
    }
    return if (count == 0) 0.0 else @sqrt(sum / @as(f64, @floatFromInt(count)));
}

test "AGC raises a quiet signal toward the target" {
    const gpa = std.testing.allocator;
    const tone = @import("tone.zig");

    const quiet = try tone.generate(gpa, mono_s16, 480 * 20, 440.0, 0.02);
    defer gpa.free(quiet);

    var agc = Agc.init(.{ .target_rms = 0.1, .max_gain = 8.0, .release = 0.1 });
    const block_bytes = 480 * mono_s16.sample_format.bytes();

    var start: usize = 0;
    while (start + block_bytes <= quiet.len) : (start += block_bytes) {
        _ = agc.processInPlace(quiet[start..][0..block_bytes], mono_s16);
    }

    try std.testing.expect(agc.gain > 4.0);
    const last_block = quiet[quiet.len - block_bytes ..];
    try std.testing.expect(blockRms(last_block, mono_s16) > 0.07);
    try std.testing.expect(blockRms(last_block, mono_s16) < 0.12);
}

test "AGC attenuates a loud signal without clipping" {
    const gpa = std.testing.allocator;
    const tone = @import("tone.zig");

    const loud = try tone.generate(gpa, mono_s16, 480 * 10, 440.0, 0.8);
    defer gpa.free(loud);

    var agc = Agc.init(.{ .target_rms = 0.1, .attack = 0.5, .min_gain = 0.05 });
    const block_bytes = 480 * mono_s16.sample_format.bytes();

    var clipped: usize = 0;
    var start: usize = 0;
    while (start + block_bytes <= loud.len) : (start += block_bytes) {
        const block = agc.processInPlace(loud[start..][0..block_bytes], mono_s16);
        clipped += block.clipped;
    }

    try std.testing.expect(clipped == 0);
    try std.testing.expect(agc.gain < 0.2);
    const last_block = loud[loud.len - block_bytes ..];
    try std.testing.expect(blockRms(last_block, mono_s16) < 0.15);
}

test "VAD detects a tone and rejects silence and very quiet input" {
    const gpa = std.testing.allocator;
    const tone = @import("tone.zig");

    var vad = Vad.init(.{ .energy_threshold = 0.01, .hangover_blocks = 0 });

    const loud = try tone.generate(gpa, mono_s16, 480, 1000.0, 0.2);
    defer gpa.free(loud);
    try std.testing.expect(vad.process(loud, mono_s16).speech);

    const quiet = try tone.generate(gpa, mono_s16, 480, 1000.0, 0.001);
    defer gpa.free(quiet);
    try std.testing.expect(!vad.process(quiet, mono_s16).speech);

    var silence: [960]u8 = @splat(0);
    try std.testing.expect(!vad.process(&silence, mono_s16).speech);
}

test "VAD hangover keeps speech active across short gaps" {
    const gpa = std.testing.allocator;
    const tone = @import("tone.zig");

    var vad = Vad.init(.{ .energy_threshold = 0.01, .hangover_blocks = 2 });
    const loud = try tone.generate(gpa, mono_s16, 480, 1000.0, 0.2);
    defer gpa.free(loud);
    var silence: [960]u8 = @splat(0);

    try std.testing.expect(vad.process(loud, mono_s16).speech);
    try std.testing.expect(vad.process(&silence, mono_s16).speech); // hangover 2 -> 1
    try std.testing.expect(vad.process(&silence, mono_s16).speech); // 1 -> 0
    try std.testing.expect(!vad.process(&silence, mono_s16).speech);
}

test "VAD zero-crossing rate is about twice the tone frequency" {
    const gpa = std.testing.allocator;
    const tone = @import("tone.zig");

    var vad = Vad.init(.{ .energy_threshold = 0.01, .hangover_blocks = 0 });
    const pcm = try tone.generate(gpa, mono_s16, 4800, 1000.0, 0.2);
    defer gpa.free(pcm);

    const result = vad.process(pcm, mono_s16);
    // 2 crossings per cycle, 1000 cycles/s, 48000 samples/s -> 0.0417.
    try std.testing.expectApproxEqAbs(0.0417, result.zcr, 0.003);
}
