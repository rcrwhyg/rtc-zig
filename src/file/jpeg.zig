//! Baseline JPEG decoder.
//!
//! Provenance: toc-topic (6.2 JPEG) + external-spec (ITU-T T.81 / JPEG) +
//! project-original. The reference `Common/File/DJpegFile.*` is a placeholder,
//! so this is an independent implementation of the baseline sequential DCT
//! subset:
//!
//!   * SOI, APPn, DQT, SOF0, DHT, DRI, SOS and EOI markers;
//!   * 8-bit samples, one or three components, 4:4:4 / 4:2:2 / 4:2:0;
//!   * canonical Huffman decoding, dequantization, floating-point 8x8 IDCT;
//!   * restart markers (RSTn);
//!   * JFIF YCbCr full-range to RGB24.
//!
//! Not supported: progressive JPEG (SOF2), arithmetic coding, CMYK, 12-bit
//! samples, and multiple scans for one image. Those are reported as
//! `error.Unsupported` instead of being decoded incorrectly.

const std = @import("std");

pub const Error = error{
    NotJpeg,
    Truncated,
    Unsupported,
    MissingFrame,
    MissingTables,
    InvalidQuantTable,
    InvalidHuffmanTable,
    InvalidScan,
} || std.mem.Allocator.Error;

pub const Image = struct {
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    /// Interleaved RGB24, `width * height * 3` bytes.
    pixels: []u8,

    pub fn deinit(self: *Image) void {
        self.gpa.free(self.pixels);
        self.* = undefined;
    }
};

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

/// `t[x][u] = 0.5 * C(u) * cos((2x+1)u*pi/16)`, so the inverse transform is
/// `sum_u sum_v t[x][u] * t[y][v] * F(u,v)`.
const idct_table: [8][8]f64 = blk: {
    var table: [8][8]f64 = undefined;
    for (0..8) |x| {
        for (0..8) |u| {
            const cu = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
            const angle = (2.0 * @as(f64, @floatFromInt(x)) + 1.0) *
                @as(f64, @floatFromInt(u)) * std.math.pi / 16.0;
            table[x][u] = 0.5 * cu * @cos(angle);
        }
    }
    break :blk table;
};

const Huffman = struct {
    min_code: [17]i32 = @splat(-1),
    max_code: [17]i32 = @splat(-1),
    val_ptr: [17]i32 = @splat(0),
    values: [256]u8 = @splat(0),
    count: usize = 0,

    fn build(counts: [16]u8, symbols: []const u8) Error!Huffman {
        var table: Huffman = .{};
        var code: i32 = 0;
        var index: usize = 0;

        for (1..17) |length| {
            const amount = counts[length - 1];
            table.min_code[length] = code;
            table.val_ptr[length] = @intCast(index);
            var i: u8 = 0;
            while (i < amount) : (i += 1) {
                if (index >= 256) return error.InvalidHuffmanTable;
                table.values[index] = symbols[index];
                index += 1;
                code += 1;
            }
            table.max_code[length] = code - 1;
            code <<= 1;
        }

        if (index != symbols.len) return error.InvalidHuffmanTable;
        table.count = index;
        return table;
    }

    fn decode(self: *const Huffman, bits: *BitReader) Error!u8 {
        var code: i32 = 0;
        var length: usize = 1;
        while (length <= 16) : (length += 1) {
            code = (code << 1) | @as(i32, try bits.readBit());
            const min = self.min_code[length];
            const max = self.max_code[length];
            if (max >= min and code >= min and code <= max) {
                const index = self.val_ptr[length] + (code - min);
                return self.values[@intCast(index)];
            }
        }
        return error.InvalidHuffmanTable;
    }
};

const BitReader = struct {
    data: []const u8,
    pos: usize = 0,
    buffer: u32 = 0,
    count: u6 = 0,
    restart_pending: bool = false,

    fn fill(self: *BitReader) Error!void {
        while (self.count <= 24) {
            if (self.restart_pending) return;
            if (self.pos >= self.data.len) return error.Truncated;

            const byte = self.data[self.pos];
            if (byte == 0xFF) {
                if (self.pos + 1 >= self.data.len) return error.Truncated;
                const next = self.data[self.pos + 1];
                if (next == 0x00) {
                    self.pos += 2;
                } else {
                    // A real marker (RSTn or EOI). Leave it for the MCU loop.
                    self.restart_pending = true;
                    return;
                }
            } else {
                self.pos += 1;
            }

            self.buffer = (self.buffer << 8) | byte;
            self.count += 8;
        }
    }

    fn readBit(self: *BitReader) Error!u1 {
        if (self.count == 0) {
            try self.fill();
            if (self.count == 0) return error.InvalidScan;
        }
        self.count -= 1;
        const shift: u5 = @intCast(self.count);
        return @intCast((self.buffer >> shift) & 1);
    }

    fn readBits(self: *BitReader, amount: u5) Error!u32 {
        var value: u32 = 0;
        var i: u5 = 0;
        while (i < amount) : (i += 1) {
            value = (value << 1) | try self.readBit();
        }
        return value;
    }

    fn byteAlign(self: *BitReader) void {
        self.buffer = 0;
        self.count = 0;
    }

    fn consumeRestart(self: *BitReader) Error!void {
        self.byteAlign();
        if (self.pos + 1 >= self.data.len) return error.Truncated;
        if (self.data[self.pos] != 0xFF) return error.InvalidScan;
        const marker = self.data[self.pos + 1];
        if (marker < 0xD0 or marker > 0xD7) return error.InvalidScan;
        self.pos += 2;
        self.restart_pending = false;
    }
};

const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    quant_id: u8,
    dc_id: u8 = 0,
    ac_id: u8 = 0,
    blocks_w: usize = 0,
    blocks_h: usize = 0,
    stride: usize = 0,
    samples: []u8 = &.{},
};

const Decoder = struct {
    gpa: std.mem.Allocator,
    data: []const u8,
    pos: usize = 0,

    width: u32 = 0,
    height: u32 = 0,
    component_count: u8 = 0,
    components: [3]Component = undefined,
    max_h: u8 = 1,
    max_v: u8 = 1,
    mcu_cols: usize = 0,
    mcu_rows: usize = 0,

    quant: [4][64]u16 = undefined,
    quant_defined: [4]bool = @splat(false),
    dc: [4]Huffman = undefined,
    ac: [4]Huffman = undefined,
    dc_defined: [4]bool = @splat(false),
    ac_defined: [4]bool = @splat(false),
    restart_interval: u16 = 0,

    fn deinit(self: *Decoder) void {
        var i: usize = 0;
        while (i < self.component_count) : (i += 1) {
            if (self.components[i].samples.len > 0) {
                self.gpa.free(self.components[i].samples);
            }
        }
    }

    fn parse(self: *Decoder) Error!void {
        if (self.data.len < 2 or self.data[0] != 0xFF or self.data[1] != 0xD8) {
            return error.NotJpeg;
        }
        self.pos = 2;

        while (self.pos < self.data.len) {
            while (self.pos < self.data.len and self.data[self.pos] != 0xFF) {
                self.pos += 1;
            }
            while (self.pos + 1 < self.data.len and self.data[self.pos + 1] == 0xFF) {
                self.pos += 1;
            }
            if (self.pos + 1 >= self.data.len) return error.Truncated;

            const marker = self.data[self.pos + 1];
            self.pos += 2;

            switch (marker) {
                0xD9 => return error.MissingFrame,
                0xDA => {
                    const segment = try self.readSegment();
                    try self.parseSos(segment);
                    return;
                },
                0xC0 => {
                    const segment = try self.readSegment();
                    try self.parseSof(segment);
                },
                0xC2 => return error.Unsupported,
                0xC4 => {
                    const segment = try self.readSegment();
                    try self.parseDht(segment);
                },
                0xDB => {
                    const segment = try self.readSegment();
                    try self.parseDqt(segment);
                },
                0xDD => {
                    const segment = try self.readSegment();
                    if (segment.len < 2) return error.Truncated;
                    self.restart_interval = try readU16(segment, 0);
                },
                0xD0...0xD7, 0x01 => {},
                else => {
                    _ = try self.readSegment();
                },
            }
        }
        return error.Truncated;
    }

    fn readSegment(self: *Decoder) Error![]const u8 {
        if (self.pos + 2 > self.data.len) return error.Truncated;
        const length = try readU16(self.data, self.pos);
        if (length < 2 or self.pos + length > self.data.len) return error.Truncated;
        const payload = self.data[self.pos + 2 .. self.pos + length];
        self.pos += length;
        return payload;
    }

    fn parseDqt(self: *Decoder, segment: []const u8) Error!void {
        var offset: usize = 0;
        while (offset < segment.len) {
            const info = segment[offset];
            offset += 1;
            const precision = info >> 4;
            const id = info & 0x0F;
            if (id >= 4 or precision > 1) return error.InvalidQuantTable;

            const bytes: usize = if (precision == 0) 64 else 128;
            if (offset + bytes > segment.len) return error.Truncated;

            var i: usize = 0;
            while (i < 64) : (i += 1) {
                const value: u16 = if (precision == 0)
                    segment[offset + i]
                else
                    try readU16(segment, offset + i * 2);
                self.quant[id][zigzag[i]] = value;
            }

            self.quant_defined[id] = true;
            offset += bytes;
        }
    }

    fn parseDht(self: *Decoder, segment: []const u8) Error!void {
        var offset: usize = 0;
        while (offset < segment.len) {
            if (offset + 17 > segment.len) return error.Truncated;
            const info = segment[offset];
            offset += 1;
            const class = info >> 4;
            const id = info & 0x0F;
            if (id >= 4 or class > 1) return error.InvalidHuffmanTable;

            var counts: [16]u8 = undefined;
            @memcpy(counts[0..], segment[offset..][0..16]);
            offset += 16;

            var total: usize = 0;
            for (counts) |count| total += count;
            if (total == 0 or total > 256 or offset + total > segment.len) {
                return error.InvalidHuffmanTable;
            }
            const table = try Huffman.build(counts, segment[offset..][0..total]);
            offset += total;

            if (class == 0) {
                self.dc[id] = table;
                self.dc_defined[id] = true;
            } else {
                self.ac[id] = table;
                self.ac_defined[id] = true;
            }
        }
    }

    fn parseSof(self: *Decoder, segment: []const u8) Error!void {
        if (self.component_count != 0) return error.Unsupported;
        if (segment.len < 6) return error.Truncated;
        if (segment[0] != 8) return error.Unsupported;

        self.height = try readU16(segment, 1);
        self.width = try readU16(segment, 3);
        const count = segment[5];
        if (self.width == 0 or self.height == 0) return error.Unsupported;
        if (count == 0 or count > 3 or segment.len < 6 + @as(usize, count) * 3) {
            return error.Unsupported;
        }

        self.component_count = count;
        self.max_h = 1;
        self.max_v = 1;

        var i: usize = 0;
        while (i < count) : (i += 1) {
            const base = 6 + i * 3;
            const id = segment[base];
            const hv = segment[base + 1];
            const h = hv >> 4;
            const v = hv & 0x0F;
            if (h == 0 or v == 0 or h > 4 or v > 4) return error.Unsupported;

            self.components[i] = .{
                .id = id,
                .h = h,
                .v = v,
                .quant_id = segment[base + 2],
            };
            self.max_h = @max(self.max_h, h);
            self.max_v = @max(self.max_v, v);
        }

        const mcu_width = @as(usize, self.max_h) * 8;
        const mcu_height = @as(usize, self.max_v) * 8;
        self.mcu_cols = (@as(usize, self.width) + mcu_width - 1) / mcu_width;
        self.mcu_rows = (@as(usize, self.height) + mcu_height - 1) / mcu_height;

        errdefer {
            var j: usize = 0;
            while (j < self.component_count) : (j += 1) {
                if (self.components[j].samples.len > 0) self.gpa.free(self.components[j].samples);
            }
        }

        i = 0;
        while (i < count) : (i += 1) {
            const component = &self.components[i];
            component.blocks_w = self.mcu_cols * component.h;
            component.blocks_h = self.mcu_rows * component.v;
            component.stride = component.blocks_w * 8;
            const size = component.stride * component.blocks_h * 8;
            component.samples = try self.gpa.alloc(u8, size);
            @memset(component.samples, 128);
        }
    }

    fn parseSos(self: *Decoder, segment: []const u8) Error!void {
        if (self.component_count == 0) return error.MissingFrame;
        if (segment.len < 1) return error.Truncated;

        const count = segment[0];
        if (count != self.component_count) return error.Unsupported;
        if (segment.len < 1 + @as(usize, count) * 2 + 3) return error.Truncated;

        var i: usize = 0;
        while (i < count) : (i += 1) {
            const id = segment[1 + i * 2];
            const tables = segment[2 + i * 2];
            const component = self.findComponent(id) orelse return error.MissingTables;
            component.dc_id = tables >> 4;
            component.ac_id = tables & 0x0F;
            if (!self.dc_defined[component.dc_id] or !self.ac_defined[component.ac_id]) {
                return error.MissingTables;
            }
            if (!self.quant_defined[component.quant_id]) return error.MissingTables;
        }

        const ss = segment[1 + @as(usize, count) * 2];
        const se = segment[2 + @as(usize, count) * 2];
        const ahal = segment[3 + @as(usize, count) * 2];
        if (ss != 0 or se != 63 or ahal != 0) return error.Unsupported;

        try self.decodeScan();
    }

    fn findComponent(self: *Decoder, id: u8) ?*Component {
        var i: usize = 0;
        while (i < self.component_count) : (i += 1) {
            if (self.components[i].id == id) return &self.components[i];
        }
        return null;
    }

    fn decodeScan(self: *Decoder) Error!void {
        var bits: BitReader = .{ .data = self.data[self.pos..] };
        var dc_prediction: [3]i32 = .{ 0, 0, 0 };
        var mcu_index: usize = 0;

        var mcu_y: usize = 0;
        while (mcu_y < self.mcu_rows) : (mcu_y += 1) {
            var mcu_x: usize = 0;
            while (mcu_x < self.mcu_cols) : (mcu_x += 1) {
                var component_index: usize = 0;
                while (component_index < self.component_count) : (component_index += 1) {
                    const component = &self.components[component_index];
                    const h: usize = component.h;
                    const v: usize = component.v;

                    var block_y: usize = 0;
                    while (block_y < v) : (block_y += 1) {
                        var block_x: usize = 0;
                        while (block_x < h) : (block_x += 1) {
                            var coefficients: [64]i32 = @splat(0);
                            try self.decodeBlock(&bits, component, &dc_prediction[component_index], &coefficients);
                            idctBlock(
                                &coefficients,
                                component.samples,
                                (mcu_x * h + block_x) * 8,
                                (mcu_y * v + block_y) * 8,
                                component.stride,
                            );
                        }
                    }
                }

                mcu_index += 1;
                const more_mcus = mcu_y + 1 < self.mcu_rows or mcu_x + 1 < self.mcu_cols;
                if (self.restart_interval != 0 and
                    mcu_index % self.restart_interval == 0 and
                    more_mcus)
                {
                    try bits.consumeRestart();
                    dc_prediction = .{ 0, 0, 0 };
                }
            }
        }
    }

    fn decodeBlock(
        self: *Decoder,
        bits: *BitReader,
        component: *const Component,
        dc_prediction: *i32,
        coefficients: *[64]i32,
    ) Error!void {
        const dc_table = &self.dc[component.dc_id];
        const ac_table = &self.ac[component.ac_id];
        const quant = &self.quant[component.quant_id];

        const dc_size = try dc_table.decode(bits);
        if (dc_size > 16) return error.InvalidScan;
        var difference: i32 = 0;
        if (dc_size != 0) {
            difference = extend(try bits.readBits(@intCast(dc_size)), dc_size);
        }
        dc_prediction.* += difference;
        coefficients[0] = dc_prediction.* * @as(i32, quant[0]);

        var k: usize = 1;
        while (k < 64) {
            const symbol = try ac_table.decode(bits);
            const run: usize = symbol >> 4;
            const size: u8 = symbol & 0x0F;
            if (size == 0) {
                if (run == 15) {
                    k += 16;
                    continue;
                }
                break;
            }
            k += run;
            if (k >= 64) return error.InvalidScan;
            const value = extend(try bits.readBits(@intCast(size)), size);
            coefficients[zigzag[k]] = value * @as(i32, quant[zigzag[k]]);
            k += 1;
        }
    }

    fn toRgb(self: *Decoder) Error!Image {
        const width: usize = self.width;
        const height: usize = self.height;
        const pixels = try self.gpa.alloc(u8, width * height * 3);
        errdefer self.gpa.free(pixels);

        if (self.component_count == 1) {
            const luma = &self.components[0];
            var y: usize = 0;
            while (y < height) : (y += 1) {
                var x: usize = 0;
                while (x < width) : (x += 1) {
                    const value = luma.samples[y * luma.stride + x];
                    const target = (y * width + x) * 3;
                    pixels[target] = value;
                    pixels[target + 1] = value;
                    pixels[target + 2] = value;
                }
            }
            return .{ .gpa = self.gpa, .width = self.width, .height = self.height, .pixels = pixels };
        }

        const luma = &self.components[0];
        const cb_component = &self.components[1];
        const cr_component = &self.components[2];

        var y: usize = 0;
        while (y < height) : (y += 1) {
            var x: usize = 0;
            while (x < width) : (x += 1) {
                const luma_value = @as(f64, @floatFromInt(luma.samples[y * luma.stride + x]));
                const cb_x = x * cb_component.h / self.max_h;
                const cb_y = y * cb_component.v / self.max_v;
                const cr_x = x * cr_component.h / self.max_h;
                const cr_y = y * cr_component.v / self.max_v;
                const cb = @as(f64, @floatFromInt(cb_component.samples[cb_y * cb_component.stride + cb_x])) - 128.0;
                const cr = @as(f64, @floatFromInt(cr_component.samples[cr_y * cr_component.stride + cr_x])) - 128.0;

                const r = luma_value + 1.402 * cr;
                const g = luma_value - 0.344136 * cb - 0.714136 * cr;
                const b = luma_value + 1.772 * cb;

                const target = (y * width + x) * 3;
                pixels[target] = clampByte(r);
                pixels[target + 1] = clampByte(g);
                pixels[target + 2] = clampByte(b);
            }
        }

        return .{ .gpa = self.gpa, .width = self.width, .height = self.height, .pixels = pixels };
    }
};

fn readU16(data: []const u8, offset: usize) Error!u16 {
    if (offset + 2 > data.len) return error.Truncated;
    return std.mem.readInt(u16, data[offset..][0..2], .big);
}

fn extend(value: u32, size: u8) i32 {
    const raw: i32 = @intCast(value);
    const threshold = @as(i32, 1) << @intCast(size - 1);
    if (raw < threshold) {
        return raw - ((@as(i32, 1) << @intCast(size)) - 1);
    }
    return raw;
}

fn clampByte(value: f64) u8 {
    const clamped = @max(0.0, @min(255.0, value));
    return @intFromFloat(@round(clamped));
}

fn idctBlock(coefficients: *const [64]i32, dst: []u8, x0: usize, y0: usize, stride: usize) void {
    var values: [64]f64 = undefined;

    for (0..8) |y| {
        for (0..8) |x| {
            var sum: f64 = 0;
            for (0..8) |v| {
                for (0..8) |u| {
                    sum += @as(f64, @floatFromInt(coefficients[v * 8 + u])) *
                        idct_table[x][u] * idct_table[y][v];
                }
            }
            values[y * 8 + x] = @max(0.0, @min(255.0, sum + 128.0));
        }
    }

    for (0..8) |y| {
        for (0..8) |x| {
            dst[(y0 + y) * stride + x0 + x] = @intFromFloat(@round(values[y * 8 + x]));
        }
    }
}

pub fn decode(gpa: std.mem.Allocator, data: []const u8) Error!Image {
    var decoder: Decoder = .{ .gpa = gpa, .data = data };
    defer decoder.deinit();
    try decoder.parse();
    return decoder.toRgb();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn loadFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, gpa, .limited(1 << 20));
}

fn averageRgb(pixels: []const u8) [3]f64 {
    var sums: [3]f64 = .{ 0, 0, 0 };
    var i: usize = 0;
    while (i < pixels.len) : (i += 3) {
        sums[0] += pixels[i];
        sums[1] += pixels[i + 1];
        sums[2] += pixels[i + 2];
    }
    const count: f64 = @floatFromInt(pixels.len / 3);
    return .{ sums[0] / count, sums[1] / count, sums[2] / count };
}

test "decodes a solid red 4:2:0 JPEG" {
    const gpa = std.testing.allocator;
    const data = try loadFile(gpa, "testdata/jpeg/red_16x16_420.jpg");
    defer gpa.free(data);

    var image = try decode(gpa, data);
    defer image.deinit();

    try std.testing.expectEqual(@as(u32, 16), image.width);
    try std.testing.expectEqual(@as(u32, 16), image.height);
    try std.testing.expectEqual(@as(usize, 16 * 16 * 3), image.pixels.len);

    const average = averageRgb(image.pixels);
    try std.testing.expect(average[0] > 240.0);
    try std.testing.expect(average[1] < 10.0);
    try std.testing.expect(average[2] < 10.0);
}

test "matches the ffmpeg RGB output for a 4:4:4 image" {
    const gpa = std.testing.allocator;
    const data = try loadFile(gpa, "testdata/jpeg/testsrc_32x32_444.jpg");
    defer gpa.free(data);
    const expected = try loadFile(gpa, "testdata/jpeg/testsrc_32x32_444.rgb");
    defer gpa.free(expected);

    var image = try decode(gpa, data);
    defer image.deinit();

    try std.testing.expectEqual(@as(usize, expected.len), image.pixels.len);
    var max_difference: u8 = 0;
    for (image.pixels, expected) |actual, reference| {
        const difference = if (actual > reference) actual - reference else reference - actual;
        max_difference = @max(max_difference, difference);
    }
    // A float IDCT and ffmpeg's integer IDCT differ by a few levels at most.
    try std.testing.expect(max_difference <= 3);
}

test "rejects a non-JPEG and a progressive marker" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotJpeg, decode(gpa, "not a jpeg"));
    const progressive = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC2, 0x00, 0x0B, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.Unsupported, decode(gpa, &progressive));
}
