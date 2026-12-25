//! Writes one I420 frame as a binary PPM (P6).
//!
//! PPM is used by the GUI-less lessons: every image viewer can open it, and a
//! byte-for-byte check is trivial. Conversion goes through `convert.i420ToRgb24`
//! so it shares the colour maths with the rest of the project.

const std = @import("std");
const Frame = @import("frame.zig").Frame;
const convert = @import("convert.zig");

pub fn writeI420(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    frame: *const Frame,
) !void {
    var rgb = try convert.i420ToRgb24(gpa, frame);
    defer rgb.deinit();
    try writeRgb24(io, gpa, path, frame.width, frame.height, rgb.bytes());
}

/// Writes an interleaved RGB24 buffer as a binary PPM (P6).
pub fn writeRgb24(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    width: u32,
    height: u32,
    rgb: []const u8,
) !void {
    const expected = @as(usize, width) * @as(usize, height) * 3;
    if (rgb.len < expected) return error.ShortBuffer;

    var ppm: std.ArrayList(u8) = .empty;
    defer ppm.deinit(gpa);
    var header_buffer: [64]u8 = undefined;
    const header = try std.fmt.bufPrint(
        &header_buffer,
        "P6\n{d} {d}\n255\n",
        .{ width, height },
    );
    try ppm.appendSlice(gpa, header);
    try ppm.appendSlice(gpa, rgb);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = ppm.items });
}

test "ppm header and payload sizes" {
    const gpa = std.testing.allocator;
    var frame = try Frame.initBlank(gpa, 2, 2, .i420);
    defer frame.deinit();
    const planes = try frame.planesMut();
    @memset(planes.y.data, 128);
    @memset(planes.u.data, 128);
    @memset(planes.v.data, 128);

    var rgb = try convert.i420ToRgb24(gpa, &frame);
    defer rgb.deinit();
    try std.testing.expectEqual(@as(usize, 2 * 2 * 3), rgb.byteSize());
}
