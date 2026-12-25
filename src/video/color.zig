//! RGB and YUV conversion, integer arithmetic only.
//!
//! Reference: `davidapp/rtcbook/Common/Video/DVideoColor.cpp`.
//!
//! Two things about the reference are worth stating up front:
//!
//!   * `DYUV2RGB::BT601` writes its three bytes in **B, G, R** order, even
//!     though the comment above it labels the formulas R, G, B. The constants
//!     match libyuv's `YuvPixel`, where the first output is blue. The function
//!     here is named `yuvToBgr` so callers cannot get it backwards.
//!   * The limited-range path assumes Y in 16..235 and U/V in 16..240; the
//!     full-range ("JPEG") path assumes 0..255 with 128 as the chroma centre.
//!     Mixing the two produces washed-out or clipped colour, so the matrix is
//!     an explicit argument rather than a default.
//!
//! No floating point: the coefficients are the same fixed-point ones the
//! reference uses, which makes the output reproducible and testable. The
//! `*_exact` matrices use 20-bit fixed point from the real-number standard
//! matrices; they are the repaired path for `U-COLOR-709-B`. The legacy
//! matrices are kept bit-exact for the upstream comparison.
//!
//! Known upstream defects and intentional deviations are tracked in
//! `doc/rtcbook/reference-defects.md`.

const std = @import("std");

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,
};

pub const Yuv = struct {
    y: u8,
    u: u8,
    v: u8,
};

pub const Matrix = enum {
    /// BT.601 studio swing: Y 16..235, chroma 16..240.
    bt601_limited,
    /// BT.709 studio swing. Same luma coefficients as BT.601 in the reference,
    /// different chroma scaling for the YUV to RGB direction.
    bt709_limited,
    /// Full swing 0..255, the "JPEG" variant in the reference.
    bt601_full,
    /// BT.709 full swing. This port adds it for completeness; the upstream
    /// reference only implements BT.709 studio swing.
    bt709_full,
    /// BT.601 studio swing with the exact real-number matrix (20-bit fixed
    /// point). Legacy `bt601_limited` is unchanged.
    bt601_exact,
    /// BT.709 studio swing with the exact real-number matrix (20-bit fixed
    /// point). Fixes the upstream 2.0 vs 2.112 blue coefficient.
    bt709_exact,
};

// ---------------------------------------------------------------------------
// RGB -> YUV
// ---------------------------------------------------------------------------

/// BT.601 limited range. `DVideoColor.cpp`: `RGBToY`.
pub fn rgbToY(r: u8, g: u8, b: u8) u8 {
    const value = (66 * @as(i32, r) + 129 * @as(i32, g) + 25 * @as(i32, b) + 0x1080) >> 8;
    return @intCast(value);
}

/// BT.601 limited range. `RGBToU`.
pub fn rgbToU(r: u8, g: u8, b: u8) u8 {
    const value = (112 * @as(i32, b) - 74 * @as(i32, g) - 38 * @as(i32, r) + 0x8000) >> 8;
    return @intCast(value);
}

/// BT.601 limited range. `RGBToV`.
pub fn rgbToV(r: u8, g: u8, b: u8) u8 {
    const value = (112 * @as(i32, r) - 94 * @as(i32, g) - 18 * @as(i32, b) + 0x8000) >> 8;
    return @intCast(value);
}

pub fn rgbToYuv(rgb: Rgb) Yuv {
    return .{
        .y = rgbToY(rgb.r, rgb.g, rgb.b),
        .u = rgbToU(rgb.r, rgb.g, rgb.b),
        .v = rgbToV(rgb.r, rgb.g, rgb.b),
    };
}

/// Full range luma. `RGBToYJ`.
pub fn rgbToYFull(r: u8, g: u8, b: u8) u8 {
    const value = (38 * @as(i32, r) + 75 * @as(i32, g) + 15 * @as(i32, b) + 64) >> 7;
    return @intCast(value);
}

/// Full range chroma. `RGBToUJ`.
pub fn rgbToUFull(r: u8, g: u8, b: u8) u8 {
    const value = (127 * @as(i32, b) - 84 * @as(i32, g) - 43 * @as(i32, r) + 0x8080) >> 8;
    return @intCast(value);
}

/// Full range chroma. `RGBToVJ`.
pub fn rgbToVFull(r: u8, g: u8, b: u8) u8 {
    const value = (127 * @as(i32, r) - 107 * @as(i32, g) - 20 * @as(i32, b) + 0x8080) >> 8;
    return @intCast(value);
}

pub fn rgbToYuvFull(rgb: Rgb) Yuv {
    return .{
        .y = rgbToYFull(rgb.r, rgb.g, rgb.b),
        .u = rgbToUFull(rgb.r, rgb.g, rgb.b),
        .v = rgbToVFull(rgb.r, rgb.g, rgb.b),
    };
}

/// BT.709 studio swing. The upstream reference has no RGB-to-YUV BT.709
/// path, so these coefficients come from the standard matrix:
/// Y = 16 + 219 * (0.2126 R + 0.7152 G + 0.0722 B),
/// U = 128 + 224 * (-0.1146 R - 0.3854 G + 0.5 B),
/// V = 128 + 224 * (0.5 R - 0.4542 G - 0.0458 B).
/// The fixed-point weights are rounded to 8 bits, matching the reference
/// functions' style.
pub fn rgbToY709Limited(r: u8, g: u8, b: u8) u8 {
    const value = (47 * @as(i32, r) + 157 * @as(i32, g) + 16 * @as(i32, b) + 0x1080) >> 8;
    return @intCast(value);
}

pub fn rgbToU709Limited(r: u8, g: u8, b: u8) u8 {
    const value = (-26 * @as(i32, r) - 86 * @as(i32, g) + 112 * @as(i32, b) + 0x8080) >> 8;
    return @intCast(value);
}

pub fn rgbToV709Limited(r: u8, g: u8, b: u8) u8 {
    const value = (112 * @as(i32, r) - 102 * @as(i32, g) - 10 * @as(i32, b) + 0x8080) >> 8;
    return @intCast(value);
}

pub fn rgbToYuv709Limited(rgb: Rgb) Yuv {
    return .{
        .y = rgbToY709Limited(rgb.r, rgb.g, rgb.b),
        .u = rgbToU709Limited(rgb.r, rgb.g, rgb.b),
        .v = rgbToV709Limited(rgb.r, rgb.g, rgb.b),
    };
}

/// BT.709 full swing. Derived from the same standard matrix with the studio
/// offsets removed. This is an extension: upstream has no full-range BT.709
/// converter.
pub fn rgbToY709Full(r: u8, g: u8, b: u8) u8 {
    const value = (54 * @as(i32, r) + 183 * @as(i32, g) + 19 * @as(i32, b) + 128) >> 8;
    return @intCast(value);
}

pub fn rgbToU709Full(r: u8, g: u8, b: u8) u8 {
    const value = (-29 * @as(i32, r) - 99 * @as(i32, g) + 128 * @as(i32, b) + 0x8080) >> 8;
    return clamp255(value);
}

pub fn rgbToV709Full(r: u8, g: u8, b: u8) u8 {
    const value = (128 * @as(i32, r) - 116 * @as(i32, g) - 12 * @as(i32, b) + 0x8080) >> 8;
    return clamp255(value);
}

pub fn rgbToYuv709Full(rgb: Rgb) Yuv {
    return .{
        .y = rgbToY709Full(rgb.r, rgb.g, rgb.b),
        .u = rgbToU709Full(rgb.r, rgb.g, rgb.b),
        .v = rgbToV709Full(rgb.r, rgb.g, rgb.b),
    };
}

/// Dispatches RGB to YUV through the same `Matrix` value used by
/// `yuvToBgr`, so a pipeline cannot mix the two directions by accident.
pub fn rgbToYuvFor(rgb: Rgb, matrix: Matrix) Yuv {
    return switch (matrix) {
        .bt601_limited => rgbToYuv(rgb),
        .bt709_limited => rgbToYuv709Limited(rgb),
        .bt601_full => rgbToYuvFull(rgb),
        .bt709_full => rgbToYuv709Full(rgb),
        .bt601_exact => exactForward(rgb, bt601_forward),
        .bt709_exact => exactForward(rgb, bt709_forward),
    };
}

// ---------------------------------------------------------------------------
// Exact matrices (20-bit fixed point)
// ---------------------------------------------------------------------------

const exact_shift: u6 = 20;
const exact_half: i64 = 1 << 19;

const ExactInverse = struct {
    y: i64,
    r_v: i64,
    g_u: i64,
    g_v: i64,
    b_u: i64,
};

// (255/219, (255/224)*1.5748, (255/224)*0.187324,
//  (255/224)*0.468124, (255/224)*1.8556) * 2^20, rounded.
const bt709_inverse = ExactInverse{
    .y = 1_220_945,
    .r_v = 1_879_825,
    .g_u = 223_607,
    .g_v = 558_796,
    .b_u = 2_215_014,
};

// (255/219, (255/224)*1.402, (255/224)*0.344136,
//  (255/224)*0.714136, (255/224)*1.772) * 2^20, rounded.
const bt601_inverse = ExactInverse{
    .y = 1_220_945,
    .r_v = 1_673_555,
    .g_u = 410_792,
    .g_v = 852_458,
    .b_u = 2_115_221,
};

const ExactForward = struct {
    y_r: i64,
    y_g: i64,
    y_b: i64,
    u_r: i64,
    u_g: i64,
    u_b: i64,
    v_r: i64,
    v_g: i64,
    v_b: i64,
};

const bt709_forward = ExactForward{
    .y_r = 191_455,
    .y_g = 644_067,
    .y_b = 65_019,
    .u_r = -105_533,
    .u_g = -355_019,
    .u_b = 460_551,
    .v_r = 460_551,
    .v_g = -418_321,
    .v_b = -42_230,
};

const bt601_forward = ExactForward{
    .y_r = 269_262,
    .y_g = 528_618,
    .y_b = 102_662,
    .u_r = -155_423,
    .u_g = -305_128,
    .u_b = 460_551,
    .v_r = 460_551,
    .v_g = -385_654,
    .v_b = -74_897,
};

fn clampExact(value: i64) u8 {
    if (value < 0) return 0;
    if (value > 255) return 255;
    return @intCast(value);
}

fn exactForward(rgb: Rgb, c: ExactForward) Yuv {
    const r: i64 = rgb.r;
    const g: i64 = rgb.g;
    const b: i64 = rgb.b;
    const y_offset = @as(i64, 16) << exact_shift;
    const chroma_offset = @as(i64, 128) << exact_shift;

    return .{
        .y = clampExact((c.y_r * r + c.y_g * g + c.y_b * b + y_offset + exact_half) >> exact_shift),
        .u = clampExact((c.u_r * r + c.u_g * g + c.u_b * b + chroma_offset + exact_half) >> exact_shift),
        .v = clampExact((c.v_r * r + c.v_g * g + c.v_b * b + chroma_offset + exact_half) >> exact_shift),
    };
}

fn exactYuvToBgr(out: *[3]u8, yuv: Yuv, c: ExactInverse) void {
    const yy = @as(i64, yuv.y) - 16;
    const uu = @as(i64, yuv.u) - 128;
    const vv = @as(i64, yuv.v) - 128;

    out[0] = clampExact((c.y * yy + c.b_u * uu + exact_half) >> exact_shift);
    out[1] = clampExact((c.y * yy - c.g_u * uu - c.g_v * vv + exact_half) >> exact_shift);
    out[2] = clampExact((c.y * yy + c.r_v * vv + exact_half) >> exact_shift);
}

// ---------------------------------------------------------------------------
// YUV -> RGB
// ---------------------------------------------------------------------------

/// Converts one pixel to three bytes in B, G, R order.
///
/// The reference names these functions `BT601`, `JPEG` and `BT709`; the
/// parameter order is `(y, u, v)` everywhere.
pub fn yuvToBgr(out: *[3]u8, yuv: Yuv, matrix: Matrix) void {
    const y: i32 = yuv.y;
    const u: i32 = yuv.u;
    const v: i32 = yuv.v;

    switch (matrix) {
        .bt601_limited => {
            const yy = (y * 0x0101 * 18997) >> 16;
            out[0] = clamp255((-((u * -128)) + yy - 17544) >> 6);
            out[1] = clamp255((-((u * 25) + (v * 52)) + yy + 8696) >> 6);
            out[2] = clamp255((-((v * -102)) + yy - 14216) >> 6);
        },
        .bt709_limited => {
            // Upstream's B line uses 128/64 = 2.0 instead of the standard 2.112.
            // Kept for bit-exactness with the reference; see
            // `U-COLOR-709-B` in `doc/rtcbook/reference-defects.md`.
            const yy = (y * 0x0101 * 18997) >> 16;
            out[0] = clamp255((-((u * -128)) + yy - 17544) >> 6);
            out[1] = clamp255((-((u * 14) + (v * 34)) + yy + 4984) >> 6);
            out[2] = clamp255((-((v * -115)) + yy - 15880) >> 6);
        },
        .bt601_full => {
            const yy = (y * 0x0101 * 16320) >> 16;
            out[0] = clamp255((-((u * -113)) + yy - 14432) >> 6);
            out[1] = clamp255((-((u * 22) + (v * 46)) + yy + 8736) >> 6);
            out[2] = clamp255((-((v * -90)) + yy - 11488) >> 6);
        },
        .bt709_full => {
            // 8-bit chroma weights: 1.8556 * 256 = 475, 0.1873 * 256 = 48,
            // 0.4681 * 256 = 120, 1.5748 * 256 = 403.
            const yy = y * 0x0100;
            out[0] = clamp255((yy + (u - 128) * 475 + 128) >> 8);
            out[1] = clamp255((yy - (u - 128) * 48 - (v - 128) * 120 + 128) >> 8);
            out[2] = clamp255((yy + (v - 128) * 403 + 128) >> 8);
        },
        .bt601_exact => exactYuvToBgr(out, yuv, bt601_inverse),
        .bt709_exact => exactYuvToBgr(out, yuv, bt709_inverse),
    }
}

/// Clamps to 0..255. `DYUV::Clamp`.
pub fn clamp255(value: i32) u8 {
    if (value < 0) return 0;
    if (value > 255) return 255;
    return @intCast(value);
}

/// Arithmetic average rounded up. `AVGB` in the reference; used when
/// subsampling chroma from a 2x2 block.
pub fn averageUp(a: u8, b: u8) u8 {
    return @intCast((@as(u16, a) + @as(u16, b) + 1) >> 1);
}

/// One chroma sample produced from a 2x2 block.
pub const Chroma = struct {
    u: u8,
    v: u8,
};

/// Converts a 2x2 RGB block to one chroma sample, the way
/// `DRGB2YUV::RAWToUVRow` averages two rows of two pixels.
pub fn rgbBlockToUv(top: [2]Rgb, bottom: [2]Rgb) Chroma {
    const r = averageUp(averageUp(top[0].r, bottom[0].r), averageUp(top[1].r, bottom[1].r));
    const g = averageUp(averageUp(top[0].g, bottom[0].g), averageUp(top[1].g, bottom[1].g));
    const b = averageUp(averageUp(top[0].b, bottom[0].b), averageUp(top[1].b, bottom[1].b));
    return .{ .u = rgbToU(r, g, b), .v = rgbToV(r, g, b) };
}

test "bt601 limited reference points" {
    // Values produced by the reference integer formulas, not by a textbook
    // rounding of the real-number matrix.
    try std.testing.expectEqual(Yuv{ .y = 16, .u = 128, .v = 128 }, rgbToYuv(.{ .r = 0, .g = 0, .b = 0 }));
    try std.testing.expectEqual(Yuv{ .y = 235, .u = 128, .v = 128 }, rgbToYuv(.{ .r = 255, .g = 255, .b = 255 }));
    try std.testing.expectEqual(Yuv{ .y = 82, .u = 90, .v = 239 }, rgbToYuv(.{ .r = 255, .g = 0, .b = 0 }));
    try std.testing.expectEqual(Yuv{ .y = 144, .u = 54, .v = 34 }, rgbToYuv(.{ .r = 0, .g = 255, .b = 0 }));
    try std.testing.expectEqual(Yuv{ .y = 41, .u = 239, .v = 110 }, rgbToYuv(.{ .r = 0, .g = 0, .b = 255 }));

    // Neutral greys keep chroma at the midpoint and only move luma.
    try std.testing.expectEqual(Yuv{ .y = 126, .u = 128, .v = 128 }, rgbToYuv(.{ .r = 128, .g = 128, .b = 128 }));
}

test "bt601 full range reference points" {
    try std.testing.expectEqual(Yuv{ .y = 0, .u = 128, .v = 128 }, rgbToYuvFull(.{ .r = 0, .g = 0, .b = 0 }));
    try std.testing.expectEqual(Yuv{ .y = 255, .u = 128, .v = 128 }, rgbToYuvFull(.{ .r = 255, .g = 255, .b = 255 }));

    const grey = rgbToYuvFull(.{ .r = 128, .g = 128, .b = 128 });
    try std.testing.expect(grey.y >= 127 and grey.y <= 129);
    try std.testing.expect(grey.u >= 127 and grey.u <= 129);
    try std.testing.expect(grey.v >= 127 and grey.v <= 129);
}

test "bt709 limited and full reference points" {
    // BT.709 studio swing. Y is truncated like the reference integer paths.
    try std.testing.expectEqual(
        Yuv{ .y = 16, .u = 128, .v = 128 },
        rgbToYuvFor(.{ .r = 0, .g = 0, .b = 0 }, .bt709_limited),
    );
    try std.testing.expectEqual(
        Yuv{ .y = 235, .u = 128, .v = 128 },
        rgbToYuvFor(.{ .r = 255, .g = 255, .b = 255 }, .bt709_limited),
    );
    try std.testing.expectEqual(
        Yuv{ .y = 63, .u = 102, .v = 240 },
        rgbToYuvFor(.{ .r = 255, .g = 0, .b = 0 }, .bt709_limited),
    );
    try std.testing.expectEqual(
        Yuv{ .y = 172, .u = 42, .v = 26 },
        rgbToYuvFor(.{ .r = 0, .g = 255, .b = 0 }, .bt709_limited),
    );
    try std.testing.expectEqual(
        Yuv{ .y = 32, .u = 240, .v = 118 },
        rgbToYuvFor(.{ .r = 0, .g = 0, .b = 255 }, .bt709_limited),
    );

    // BT.709 full swing (extension; no upstream counterpart).
    try std.testing.expectEqual(
        Yuv{ .y = 0, .u = 128, .v = 128 },
        rgbToYuvFor(.{ .r = 0, .g = 0, .b = 0 }, .bt709_full),
    );
    try std.testing.expectEqual(
        Yuv{ .y = 255, .u = 128, .v = 128 },
        rgbToYuvFor(.{ .r = 255, .g = 255, .b = 255 }, .bt709_full),
    );
    try std.testing.expectEqual(
        Yuv{ .y = 54, .u = 99, .v = 255 },
        rgbToYuvFor(.{ .r = 255, .g = 0, .b = 0 }, .bt709_full),
    );
    try std.testing.expectEqual(
        Yuv{ .y = 182, .u = 29, .v = 12 },
        rgbToYuvFor(.{ .r = 0, .g = 255, .b = 0 }, .bt709_full),
    );
    try std.testing.expectEqual(
        Yuv{ .y = 19, .u = 255, .v = 116 },
        rgbToYuvFor(.{ .r = 0, .g = 0, .b = 255 }, .bt709_full),
    );
}

test "rgbToYuvFor dispatches to the matching direct functions" {
    const samples = [_]Rgb{
        .{ .r = 0, .g = 0, .b = 0 },
        .{ .r = 255, .g = 255, .b = 255 },
        .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },
        .{ .r = 0, .g = 0, .b = 255 },
        .{ .r = 30, .g = 60, .b = 90 },
        .{ .r = 200, .g = 150, .b = 100 },
    };

    for (samples) |rgb| {
        try std.testing.expectEqual(rgbToYuv(rgb), rgbToYuvFor(rgb, .bt601_limited));
        try std.testing.expectEqual(rgbToYuvFull(rgb), rgbToYuvFor(rgb, .bt601_full));
        try std.testing.expectEqual(rgbToYuv709Limited(rgb), rgbToYuvFor(rgb, .bt709_limited));
        try std.testing.expectEqual(rgbToYuv709Full(rgb), rgbToYuvFor(rgb, .bt709_full));
    }
}

test "bt709 limited round trip stays within the upstream approximation" {
    // The upstream BT.709 limited matrix reuses the BT.601 blue coefficient
    // (2.0 instead of 2.112), so saturated green and blue come back up to
    // about 12 levels low. Keep the reference matrix and state the bound.
    const tolerance = 13;
    const samples = [_]Rgb{
        .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },
        .{ .r = 0, .g = 0, .b = 255 },
        .{ .r = 255, .g = 255, .b = 0 },
        .{ .r = 0, .g = 255, .b = 255 },
        .{ .r = 255, .g = 0, .b = 255 },
        .{ .r = 30, .g = 60, .b = 90 },
        .{ .r = 200, .g = 150, .b = 100 },
    };

    for (samples) |rgb| {
        var out: [3]u8 = undefined;
        yuvToBgr(&out, rgbToYuvFor(rgb, .bt709_limited), .bt709_limited);
        // B, G, R order.
        try std.testing.expect(@abs(@as(i32, out[2]) - @as(i32, rgb.r)) <= tolerance);
        try std.testing.expect(@abs(@as(i32, out[1]) - @as(i32, rgb.g)) <= tolerance);
        try std.testing.expect(@abs(@as(i32, out[0]) - @as(i32, rgb.b)) <= tolerance);
    }
}

test "bt709 full round trip stays within three levels" {
    const samples = [_]Rgb{
        .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },
        .{ .r = 0, .g = 0, .b = 255 },
        .{ .r = 255, .g = 255, .b = 0 },
        .{ .r = 0, .g = 255, .b = 255 },
        .{ .r = 255, .g = 0, .b = 255 },
        .{ .r = 30, .g = 60, .b = 90 },
        .{ .r = 200, .g = 150, .b = 100 },
    };

    for (samples) |rgb| {
        var out: [3]u8 = undefined;
        yuvToBgr(&out, rgbToYuvFor(rgb, .bt709_full), .bt709_full);
        try std.testing.expect(@abs(@as(i32, out[2]) - @as(i32, rgb.r)) <= 3);
        try std.testing.expect(@abs(@as(i32, out[1]) - @as(i32, rgb.g)) <= 3);
        try std.testing.expect(@abs(@as(i32, out[0]) - @as(i32, rgb.b)) <= 3);
    }
}

test "yuv to bgr is exact for black and white" {
    var out: [3]u8 = undefined;

    yuvToBgr(&out, .{ .y = 16, .u = 128, .v = 128 }, .bt601_limited);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, out);

    yuvToBgr(&out, .{ .y = 235, .u = 128, .v = 128 }, .bt601_limited);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, out);

    yuvToBgr(&out, .{ .y = 0, .u = 128, .v = 128 }, .bt601_full);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, out);

    yuvToBgr(&out, .{ .y = 255, .u = 128, .v = 128 }, .bt601_full);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, out);

    yuvToBgr(&out, .{ .y = 0, .u = 128, .v = 128 }, .bt709_full);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, out);

    yuvToBgr(&out, .{ .y = 255, .u = 128, .v = 128 }, .bt709_full);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, out);
}

test "bt601 round trip stays within four levels" {
    // The 8-bit intermediates lose a few levels on saturated colours: cyan, for
    // example, comes back with blue off by 3. Black and white are exact and are
    // asserted separately.
    const tolerance = 4;
    const samples = [_]Rgb{
        .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },
        .{ .r = 0, .g = 0, .b = 255 },
        .{ .r = 255, .g = 255, .b = 0 },
        .{ .r = 0, .g = 255, .b = 255 },
        .{ .r = 255, .g = 0, .b = 255 },
        .{ .r = 30, .g = 60, .b = 90 },
        .{ .r = 200, .g = 150, .b = 100 },
    };

    for (samples) |rgb| {
        var out: [3]u8 = undefined;
        yuvToBgr(&out, rgbToYuv(rgb), .bt601_limited);
        // B, G, R order.
        try std.testing.expect(@abs(@as(i32, out[2]) - @as(i32, rgb.r)) <= tolerance);
        try std.testing.expect(@abs(@as(i32, out[1]) - @as(i32, rgb.g)) <= tolerance);
        try std.testing.expect(@abs(@as(i32, out[0]) - @as(i32, rgb.b)) <= tolerance);
    }
}

test "bt709 differs from bt601 only in chroma scaling" {
    var bt601: [3]u8 = undefined;
    var bt709: [3]u8 = undefined;

    // A saturated red is far enough from the axis to expose the difference.
    const yuv: Yuv = .{ .y = 82, .u = 90, .v = 239 };
    yuvToBgr(&bt601, yuv, .bt601_limited);
    yuvToBgr(&bt709, yuv, .bt709_limited);

    try std.testing.expect(!std.mem.eql(u8, &bt601, &bt709));
    // Luma-only input is identical under both matrices.
    const grey: Yuv = .{ .y = 128, .u = 128, .v = 128 };
    yuvToBgr(&bt601, grey, .bt601_limited);
    yuvToBgr(&bt709, grey, .bt709_limited);
    try std.testing.expectEqual(bt601, bt709);
}

/// Golden output from `tools/interop/color_probe.cpp`, which executes the
/// upstream formulas. Regenerate with `zig build interop`.
const reference_vectors = @embedFile("color_vectors.txt");

test "matches the upstream C++ colour matrices bit for bit" {
    var lines = std.mem.splitScalar(u8, reference_vectors, '\n');
    var checked: usize = 0;

    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        var fields = std.mem.tokenizeScalar(u8, trimmed, ' ');
        const tag = fields.next() orelse return error.TestUnexpectedResult;

        var values: [6]u8 = undefined;
        var count: usize = 0;
        while (fields.next()) |field| : (count += 1) {
            if (count >= values.len) return error.TestUnexpectedResult;
            values[count] = try std.fmt.parseInt(u8, field, 10);
        }
        if (count != values.len) return error.TestUnexpectedResult;

        if (std.mem.eql(u8, tag, "yuv")) {
            const actual = rgbToYuv(.{ .r = values[0], .g = values[1], .b = values[2] });
            try std.testing.expectEqual(
                Yuv{ .y = values[3], .u = values[4], .v = values[5] },
                actual,
            );
        } else if (std.mem.eql(u8, tag, "yuvj")) {
            const actual = rgbToYuvFull(.{ .r = values[0], .g = values[1], .b = values[2] });
            try std.testing.expectEqual(
                Yuv{ .y = values[3], .u = values[4], .v = values[5] },
                actual,
            );
        } else {
            const matrix: Matrix = if (std.mem.eql(u8, tag, "bgr601"))
                .bt601_limited
            else if (std.mem.eql(u8, tag, "bgr709"))
                .bt709_limited
            else if (std.mem.eql(u8, tag, "bgrjpeg"))
                .bt601_full
            else
                return error.TestUnexpectedResult;

            var out: [3]u8 = undefined;
            yuvToBgr(&out, .{ .y = values[0], .u = values[1], .v = values[2] }, matrix);
            try std.testing.expectEqual([3]u8{ values[3], values[4], values[5] }, out);
        }

        checked += 1;
    }

    try std.testing.expectEqual(@as(usize, 850), checked);
}

/// Generated by `tools/color_exact_vectors.py` from the real-number matrices.
const exact_vectors = @embedFile("color_exact_vectors.txt");

test "exact matrices match the independent vectors" {
    var lines = std.mem.splitScalar(u8, exact_vectors, '\n');
    var checked: usize = 0;

    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        var fields = std.mem.tokenizeScalar(u8, trimmed, ' ');
        const tag = fields.next() orelse return error.TestUnexpectedResult;

        var values: [6]u8 = undefined;
        var count: usize = 0;
        while (fields.next()) |field| : (count += 1) {
            if (count >= values.len) return error.TestUnexpectedResult;
            values[count] = try std.fmt.parseInt(u8, field, 10);
        }
        if (count != values.len) return error.TestUnexpectedResult;

        if (std.mem.startsWith(u8, tag, "fwd")) {
            const matrix: Matrix = if (std.mem.eql(u8, tag, "fwd709")) .bt709_exact else .bt601_exact;
            const actual = rgbToYuvFor(.{ .r = values[0], .g = values[1], .b = values[2] }, matrix);
            try std.testing.expectEqual(
                Yuv{ .y = values[3], .u = values[4], .v = values[5] },
                actual,
            );
        } else {
            const matrix: Matrix = if (std.mem.eql(u8, tag, "bgr709")) .bt709_exact else .bt601_exact;
            var out: [3]u8 = undefined;
            yuvToBgr(&out, .{ .y = values[0], .u = values[1], .v = values[2] }, matrix);
            try std.testing.expectEqual([3]u8{ values[3], values[4], values[5] }, out);
        }

        checked += 1;
    }

    try std.testing.expectEqual(@as(usize, 1372), checked);
}

test "exact round trip stays within one level" {
    const samples = [_]Rgb{
        .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },
        .{ .r = 0, .g = 0, .b = 255 },
        .{ .r = 255, .g = 255, .b = 0 },
        .{ .r = 0, .g = 255, .b = 255 },
        .{ .r = 255, .g = 0, .b = 255 },
        .{ .r = 30, .g = 60, .b = 90 },
        .{ .r = 200, .g = 150, .b = 100 },
        .{ .r = 128, .g = 128, .b = 128 },
    };

    for (samples) |rgb| {
        inline for (.{ Matrix.bt601_exact, Matrix.bt709_exact }) |matrix| {
            var out: [3]u8 = undefined;
            yuvToBgr(&out, rgbToYuvFor(rgb, matrix), matrix);
            try std.testing.expect(@abs(@as(i32, out[0]) - @as(i32, rgb.b)) <= 1);
            try std.testing.expect(@abs(@as(i32, out[1]) - @as(i32, rgb.g)) <= 1);
            try std.testing.expect(@abs(@as(i32, out[2]) - @as(i32, rgb.r)) <= 1);
        }
    }
}

test "exact bt709 repairs the blue coefficient" {
    // With the upstream 2.0 coefficient this sample comes back 7 levels low.
    const yuv = Yuv{ .y = 100, .u = 192, .v = 128 };
    var legacy: [3]u8 = undefined;
    var exact: [3]u8 = undefined;
    yuvToBgr(&legacy, yuv, .bt709_limited);
    yuvToBgr(&exact, yuv, .bt709_exact);

    try std.testing.expectEqual(@as(u8, 226), legacy[0]);
    try std.testing.expectEqual(@as(u8, 233), exact[0]);
    try std.testing.expectEqual(legacy[1], exact[1]);
    try std.testing.expectEqual(legacy[2], exact[2]);
}

test "clamp and average helpers" {
    try std.testing.expectEqual(@as(u8, 0), clamp255(-1000));
    try std.testing.expectEqual(@as(u8, 0), clamp255(-1));
    try std.testing.expectEqual(@as(u8, 255), clamp255(256));
    try std.testing.expectEqual(@as(u8, 128), clamp255(128));

    try std.testing.expectEqual(@as(u8, 1), averageUp(0, 1));
    try std.testing.expectEqual(@as(u8, 1), averageUp(1, 1));
    try std.testing.expectEqual(@as(u8, 255), averageUp(255, 255));
}

test "2x2 block chroma matches the reference row arithmetic" {
    const red: Rgb = .{ .r = 255, .g = 0, .b = 0 };
    const blue: Rgb = .{ .r = 0, .g = 0, .b = 255 };
    const uv = rgbBlockToUv(.{ red, blue }, .{ red, blue });

    // Average of red and blue is (128, 0, 128).
    try std.testing.expectEqual(rgbToU(128, 0, 128), uv.u);
    try std.testing.expectEqual(rgbToV(128, 0, 128), uv.v);
}
