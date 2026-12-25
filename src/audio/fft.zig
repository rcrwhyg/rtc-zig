//! In-place radix-2 FFT for power-of-two sizes.
//!
//! Only what the audio lessons need: a forward and an inverse transform on a
//! caller-owned complex array. No allocation, no planner, no real-input
//! special case. The transform is the textbook iterative Cooley-Tukey form
//! with bit-reversal permutation and precomputed twiddles per stage.
//!
//! Used by `audio/ans.zig` for spectral-subtraction noise suppression.

const std = @import("std");

pub const Complex = struct {
    re: f64,
    im: f64,
};

fn add(a: Complex, b: Complex) Complex {
    return .{ .re = a.re + b.re, .im = a.im + b.im };
}

fn sub(a: Complex, b: Complex) Complex {
    return .{ .re = a.re - b.re, .im = a.im - b.im };
}

fn mul(a: Complex, b: Complex) Complex {
    return .{
        .re = a.re * b.re - a.im * b.im,
        .im = a.re * b.im + a.im * b.re,
    };
}

fn log2Comptime(comptime n: usize) comptime_int {
    var bits: comptime_int = 0;
    var value: comptime_int = n;
    while (value > 1) : (value >>= 1) bits += 1;
    return bits;
}

fn reverseBits(value: usize, comptime bits: usize) usize {
    var source = value;
    var result: usize = 0;
    var i: usize = 0;
    while (i < bits) : (i += 1) {
        result = (result << 1) | (source & 1);
        source >>= 1;
    }
    return result;
}

fn bitReverse(comptime n: usize, data: *[n]Complex) void {
    const bits = comptime log2Comptime(n);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const j = reverseBits(i, bits);
        if (j > i) std.mem.swap(Complex, &data[i], &data[j]);
    }
}

/// Forward transform: `X[k] = sum_t x[t] * exp(-2*pi*i*k*t/n)`.
/// `n` must be a power of two and at least 2.
pub fn fft(comptime n: usize, data: *[n]Complex) void {
    comptime {
        if (n < 2 or (n & (n - 1)) != 0) {
            @compileError("fft size must be a power of two >= 2");
        }
    }

    bitReverse(n, data);

    var len: usize = 2;
    while (len <= n) : (len *= 2) {
        const half = len / 2;
        const angle = -2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        const twiddle = Complex{ .re = @cos(angle), .im = @sin(angle) };

        var start: usize = 0;
        while (start < n) : (start += len) {
            var w = Complex{ .re = 1.0, .im = 0.0 };
            var j: usize = 0;
            while (j < half) : (j += 1) {
                const even = data[start + j];
                const odd = mul(data[start + j + half], w);
                data[start + j] = add(even, odd);
                data[start + j + half] = sub(even, odd);
                w = mul(w, twiddle);
            }
        }
    }
}

/// Inverse transform, including the `1/n` scale.
pub fn ifft(comptime n: usize, data: *[n]Complex) void {
    for (data) |*value| value.im = -value.im;
    fft(n, data);

    const scale = 1.0 / @as(f64, @floatFromInt(n));
    for (data) |*value| {
        value.re *= scale;
        value.im = -value.im * scale;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "a cosine lands in the expected two bins" {
    const n = 64;
    const bin = 5;
    var data: [n]Complex = undefined;

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const angle = 2.0 * std.math.pi * @as(f64, bin) *
            @as(f64, @floatFromInt(i)) / @as(f64, n);
        data[i] = .{ .re = @cos(angle), .im = 0.0 };
    }

    fft(n, &data);

    try std.testing.expectApproxEqAbs(@as(f64, n / 2), @abs(data[bin].re), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, n / 2), @abs(data[n - bin].re), 1e-9);

    // Everything outside the cosine pair is numerical noise.
    i = 0;
    while (i < n) : (i += 1) {
        if (i == bin or i == n - bin) continue;
        const magnitude = @sqrt(data[i].re * data[i].re + data[i].im * data[i].im);
        try std.testing.expect(magnitude < 1e-9);
    }
}

test "inverse transform restores the input" {
    const n = 128;
    var original: [n]Complex = undefined;
    var data: [n]Complex = undefined;

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const t = @as(f64, @floatFromInt(i));
        const value = @sin(0.13 * t) + 0.4 * @cos(0.37 * t) + 0.1 * @sin(1.7 * t);
        original[i] = .{ .re = value, .im = 0.0 };
        data[i] = original[i];
    }

    fft(n, &data);
    ifft(n, &data);

    for (original, data) |expected, actual| {
        try std.testing.expectApproxEqAbs(expected.re, actual.re, 1e-9);
        try std.testing.expectApproxEqAbs(expected.im, actual.im, 1e-9);
    }
}

test "an impulse transforms to a flat spectrum" {
    const n = 32;
    var data: [n]Complex = @splat(.{ .re = 0.0, .im = 0.0 });
    data[0].re = 1.0;

    fft(n, &data);
    for (data) |value| {
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), value.re, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), value.im, 1e-12);
    }
}
