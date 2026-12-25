//! Minimal BMP reader and 24-bit writer.
//!
//! Reference: `davidapp/rtcbook/Common/File/DBmpFile.h/.cpp`.
//!
//! The upstream loader trusts the file: it reads the 14 and 40 byte headers,
//! treats everything after offset 54 as pixel data, assumes 24 bits per pixel
//! and always uses `GetAlignWidth24`, ignoring `biHeight`'s sign and
//! `biCompression`. The parser here validates what it needs and understands
//! the two things that actually change the layout:
//!
//!   * a negative `biHeight` means the rows are stored top-down;
//!   * `biCompression` must be `BI_RGB`; paletted and bitfield variants are
//!     rejected instead of being read as garbage.
//!
//! `make24Bitmap` deliberately differs from `DBmpFile::Make24BitBitmap`: the
//! upstream helper expects the caller to hand it already padded, bottom-up BGR
//! rows, which is easy to get wrong. This writer takes tightly packed top-down
//! RGB and does the flipping and padding itself.

const std = @import("std");

pub const file_header_bytes: usize = 14;
pub const info_header_bytes: usize = 40;
pub const header_bytes: usize = file_header_bytes + info_header_bytes;

pub const Error = error{
    NotBmp,
    Truncated,
    /// The info header is smaller than the 40-byte BITMAPINFOHEADER.
    UnsupportedHeader,
    /// `biPlanes` is not 1, or a dimension is zero.
    Malformed,
    /// Anything but 24 or 32 bits per pixel.
    UnsupportedBitCount,
    /// Anything but `BI_RGB`.
    UnsupportedCompression,
    /// The declared pixels do not fit in the file.
    SizeMismatch,
    /// `make24Bitmap` was given a buffer of the wrong length.
    WrongPixelCount,
};

pub const Compression = enum(u32) {
    rgb = 0,
    rle8 = 1,
    rle4 = 2,
    bitfields = 3,
    jpeg = 4,
    png = 5,
    _,
};

pub const Pixel = struct {
    r: u8,
    g: u8,
    b: u8,
};

/// Parsed header plus the derived geometry. Slices still belong to the caller.
pub const Info = struct {
    /// `biSize` of the info header; 40 for a plain BMP.
    header_size: u32,
    /// Where the pixel array starts.
    pixel_offset: u32,
    /// Absolute width in pixels.
    width: u32,
    /// Absolute height in pixels.
    height: u32,
    planes: u16,
    bit_count: u16,
    compression: Compression,
    /// `biSizeImage` as stored; often zero for `BI_RGB`.
    size_image: u32,
    /// Rows are stored from the top down (negative `biHeight`).
    top_down: bool,
    /// Bytes per row, including the padding that aligns rows to 4 bytes.
    stride: usize,
    /// Bytes the pixel array should occupy.
    pixel_bytes: usize,
    /// Value of the `bfSize` field, which some writers get wrong.
    declared_file_size: u32,
};

/// Bytes per row for `width` pixels at `bit_count` bits, padded to 4 bytes.
/// `DBmpFile::GetAlignWidth24` for the 24-bit case.
pub fn rowStride(width: u32, bit_count: u16) usize {
    const bits = @as(usize, width) * bit_count;
    return (bits + 31) / 32 * 4;
}

pub fn parse(data: []const u8) Error!Info {
    if (data.len < header_bytes) return error.Truncated;
    if (!std.mem.eql(u8, data[0..2], "BM")) return error.NotBmp;

    const declared_file_size = std.mem.readInt(u32, data[2..6], .little);
    const pixel_offset = std.mem.readInt(u32, data[10..14], .little);

    const header_size = std.mem.readInt(u32, data[14..18], .little);
    if (header_size < info_header_bytes) return error.UnsupportedHeader;

    const raw_width = std.mem.readInt(i32, data[18..22], .little);
    const raw_height = std.mem.readInt(i32, data[22..26], .little);
    const planes = std.mem.readInt(u16, data[26..28], .little);
    const bit_count = std.mem.readInt(u16, data[28..30], .little);
    const compression_int = std.mem.readInt(u32, data[30..34], .little);
    const size_image = std.mem.readInt(u32, data[34..38], .little);

    if (planes != 1) return error.Malformed;
    if (raw_width <= 0 or raw_height == 0) return error.Malformed;

    if (bit_count != 24 and bit_count != 32) return error.UnsupportedBitCount;
    const compression: Compression = @fromBackingInt(compression_int);
    if (compression != .rgb) return error.UnsupportedCompression;

    const width: u32 = @intCast(raw_width);
    const top_down = raw_height < 0;
    const height: u32 = @intCast(if (top_down) -raw_height else raw_height);

    const stride = rowStride(width, bit_count);
    const pixel_bytes = stride * height;
    const start: usize = pixel_offset;
    if (start < header_bytes or start + pixel_bytes > data.len) return error.SizeMismatch;

    return .{
        .header_size = header_size,
        .pixel_offset = pixel_offset,
        .width = width,
        .height = height,
        .planes = planes,
        .bit_count = bit_count,
        .compression = compression,
        .size_image = size_image,
        .top_down = top_down,
        .stride = stride,
        .pixel_bytes = pixel_bytes,
        .declared_file_size = declared_file_size,
    };
}

/// Offset of the first byte of image row `y`, counted from the top of the
/// image regardless of the storage order.
pub fn rowOffset(info: Info, y: u32) usize {
    if (info.top_down) {
        return info.pixel_offset + y * info.stride;
    }
    return info.pixel_offset + (info.height - 1 - y) * info.stride;
}

/// Reads one pixel, with `y` counted from the top. Returns null when the
/// coordinates are outside the image.
pub fn pixelAt(info: Info, data: []const u8, x: u32, y: u32) ?Pixel {
    if (x >= info.width or y >= info.height) return null;

    const bytes_per_pixel = info.bit_count / 8;
    const offset = rowOffset(info, y) + @as(usize, x) * bytes_per_pixel;
    if (offset + bytes_per_pixel > data.len) return null;

    return .{
        .b = data[offset],
        .g = data[offset + 1],
        .r = data[offset + 2],
    };
}

/// Builds a 24-bit BMP from tightly packed, top-down RGB rows.
///
/// The returned buffer is owned by the caller. Rows are flipped to bottom-up
/// and padded, as the format requires.
pub fn make24Bitmap(
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    rgb_top_down: []const u8,
) (Error || std.mem.Allocator.Error)![]u8 {
    const expected = @as(usize, width) * height * 3;
    if (rgb_top_down.len != expected) return error.WrongPixelCount;
    if (width == 0 or height == 0) return error.Malformed;

    const stride = rowStride(width, 24);
    const pixel_bytes = stride * height;
    const file_size = header_bytes + pixel_bytes;

    const out = try gpa.alloc(u8, file_size);
    @memset(out, 0);

    // BITMAPFILEHEADER
    out[0] = 'B';
    out[1] = 'M';
    std.mem.writeInt(u32, out[2..6], @intCast(file_size), .little);
    std.mem.writeInt(u32, out[10..14], header_bytes, .little);

    // BITMAPINFOHEADER
    std.mem.writeInt(u32, out[14..18], info_header_bytes, .little);
    std.mem.writeInt(i32, out[18..22], @intCast(width), .little);
    std.mem.writeInt(i32, out[22..26], @intCast(height), .little);
    std.mem.writeInt(u16, out[26..28], 1, .little);
    std.mem.writeInt(u16, out[28..30], 24, .little);
    std.mem.writeInt(u32, out[30..34], 0, .little); // BI_RGB
    std.mem.writeInt(u32, out[34..38], @intCast(pixel_bytes), .little);

    // Pixels: RGB in memory, BGR in the file, rows bottom-up.
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const dst_row = header_bytes + @as(usize, height - 1 - y) * stride;
        const src_row = @as(usize, y) * width * 3;
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const src = src_row + @as(usize, x) * 3;
            const dst = dst_row + @as(usize, x) * 3;
            out[dst] = rgb_top_down[src + 2];
            out[dst + 1] = rgb_top_down[src + 1];
            out[dst + 2] = rgb_top_down[src];
        }
    }

    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// 3x2 image: red, green, blue / white, grey, black. Top-down RGB.
const sample_pixels = [_]u8{
    255, 0,   0,   0,   255, 0,   0, 0, 255,
    255, 255, 255, 128, 128, 128, 0, 0, 0,
};

test "round trip through the writer and parser" {
    const gpa = std.testing.allocator;

    const bytes = try make24Bitmap(gpa, 3, 2, &sample_pixels);
    defer gpa.free(bytes);

    // 3 pixels * 3 bytes = 9, padded to 12 per row; 2 rows.
    try std.testing.expectEqual(header_bytes + 24, bytes.len);

    const info = try parse(bytes);
    try std.testing.expectEqual(@as(u32, 3), info.width);
    try std.testing.expectEqual(@as(u32, 2), info.height);
    try std.testing.expectEqual(@as(u16, 24), info.bit_count);
    try std.testing.expectEqual(@as(usize, 12), info.stride);
    try std.testing.expect(!info.top_down);

    for (0..2) |y| {
        for (0..3) |x| {
            const expected = Pixel{
                .r = sample_pixels[(y * 3 + x) * 3],
                .g = sample_pixels[(y * 3 + x) * 3 + 1],
                .b = sample_pixels[(y * 3 + x) * 3 + 2],
            };
            const actual = pixelAt(info, bytes, @intCast(x), @intCast(y)).?;
            try std.testing.expectEqual(expected, actual);
        }
    }
}

test "rows are written bottom-up and marked as such" {
    const gpa = std.testing.allocator;
    const bytes = try make24Bitmap(gpa, 3, 2, &sample_pixels);
    defer gpa.free(bytes);

    // The first row in the file is the bottom image row: white, grey, black.
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 255, 255, 128, 128, 128, 0, 0, 0 },
        bytes[header_bytes..][0..9],
    );
    // The last row in the file is the top image row: red, green, blue as B, G, R.
    const last_row = header_bytes + 12;
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0, 0, 255, 0, 255, 0, 255, 0, 0 },
        bytes[last_row..][0..9],
    );
}

test "top-down images are read without flipping" {
    const gpa = std.testing.allocator;
    const bytes = try make24Bitmap(gpa, 3, 2, &sample_pixels);
    defer gpa.free(bytes);

    // Flip the height sign to declare top-down storage.
    var top_down = try gpa.dupe(u8, bytes);
    defer gpa.free(top_down);
    std.mem.writeInt(i32, top_down[22..26], -2, .little);

    const info = try parse(top_down);
    try std.testing.expect(info.top_down);
    try std.testing.expectEqual(@as(u32, 2), info.height);

    // Row 0 of the file is now row 0 of the image, and the file was written
    // bottom-up, so the first row is white.
    const first = pixelAt(info, top_down, 0, 0).?;
    try std.testing.expectEqual(Pixel{ .r = 255, .g = 255, .b = 255 }, first);
    // The second row is red.
    const second = pixelAt(info, top_down, 0, 1).?;
    try std.testing.expectEqual(Pixel{ .r = 255, .g = 0, .b = 0 }, second);
}

test "malformed headers are rejected with a reason" {
    const gpa = std.testing.allocator;
    const bytes = try make24Bitmap(gpa, 3, 2, &sample_pixels);
    defer gpa.free(bytes);

    try std.testing.expectError(error.Truncated, parse(bytes[0..40]));

    var bad = try gpa.dupe(u8, bytes);
    defer gpa.free(bad);

    bad[0] = 'P';
    try std.testing.expectError(error.NotBmp, parse(bad));
    bad[0] = 'B';

    std.mem.writeInt(u16, bad[28..30], 8, .little);
    try std.testing.expectError(error.UnsupportedBitCount, parse(bad));
    std.mem.writeInt(u16, bad[28..30], 24, .little);

    std.mem.writeInt(u32, bad[30..34], 1, .little);
    try std.testing.expectError(error.UnsupportedCompression, parse(bad));
    std.mem.writeInt(u32, bad[30..34], 0, .little);

    std.mem.writeInt(u16, bad[26..28], 2, .little);
    try std.testing.expectError(error.Malformed, parse(bad));
    std.mem.writeInt(u16, bad[26..28], 1, .little);

    std.mem.writeInt(u32, bad[14..18], 12, .little);
    try std.testing.expectError(error.UnsupportedHeader, parse(bad));
}

test "a truncated pixel array is a size mismatch" {
    const gpa = std.testing.allocator;
    const bytes = try make24Bitmap(gpa, 3, 2, &sample_pixels);
    defer gpa.free(bytes);

    try std.testing.expectError(error.SizeMismatch, parse(bytes[0 .. bytes.len - 1]));
}

test "pixel access is bounds checked" {
    const gpa = std.testing.allocator;
    const bytes = try make24Bitmap(gpa, 3, 2, &sample_pixels);
    defer gpa.free(bytes);
    const info = try parse(bytes);

    try std.testing.expect(pixelAt(info, bytes, 3, 0) == null);
    try std.testing.expect(pixelAt(info, bytes, 0, 2) == null);
    try std.testing.expect(pixelAt(info, bytes, 2, 1) != null);
}

test "writer validates its input" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.WrongPixelCount, make24Bitmap(gpa, 3, 2, sample_pixels[0..17]));
    try std.testing.expectError(error.Malformed, make24Bitmap(gpa, 0, 2, &.{}));
}

test "32 bit pixels ignore the alpha byte" {
    // 2x1 image, 32 bits per pixel, BI_RGB: stride 8, 62 bytes total.
    var bytes: [header_bytes + 8]u8 = @splat(0);
    bytes[0] = 'B';
    bytes[1] = 'M';
    std.mem.writeInt(u32, bytes[2..6], @intCast(bytes.len), .little);
    std.mem.writeInt(u32, bytes[10..14], header_bytes, .little);
    std.mem.writeInt(u32, bytes[14..18], info_header_bytes, .little);
    std.mem.writeInt(i32, bytes[18..22], 2, .little);
    std.mem.writeInt(i32, bytes[22..26], 1, .little);
    std.mem.writeInt(u16, bytes[26..28], 1, .little);
    std.mem.writeInt(u16, bytes[28..30], 32, .little);

    const first: [4]u8 = .{ 10, 20, 30, 40 };
    const second: [4]u8 = .{ 50, 60, 70, 80 };
    @memcpy(bytes[header_bytes..][0..4], &first);
    @memcpy(bytes[header_bytes + 4 ..][0..4], &second);

    const info = try parse(&bytes);
    try std.testing.expectEqual(@as(usize, 8), info.stride);
    try std.testing.expectEqual(Pixel{ .r = 30, .g = 20, .b = 10 }, pixelAt(info, &bytes, 0, 0).?);
    try std.testing.expectEqual(Pixel{ .r = 70, .g = 60, .b = 50 }, pixelAt(info, &bytes, 1, 0).?);
}

test "row stride matches the BMP alignment rule" {
    // GetAlignWidth24: 3*w rounded up to a multiple of 4.
    try std.testing.expectEqual(@as(usize, 12), rowStride(3, 24));
    try std.testing.expectEqual(@as(usize, 12), rowStride(4, 24));
    try std.testing.expectEqual(@as(usize, 16), rowStride(5, 24));
    try std.testing.expectEqual(@as(usize, 1556), rowStride(518, 24));
    try std.testing.expectEqual(@as(usize, 8), rowStride(2, 32));
}
