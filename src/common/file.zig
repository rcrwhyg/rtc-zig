//! File helpers shared by lessons.
//!
//! Lessons usually want a bounded prefix of a file rather than all of it, so
//! `readFileAlloc` (which fails when the file exceeds the limit) is not the
//! right tool. `readPrefix` reads at most `limit` bytes and grows its result
//! buffer only as data arrives.

const std = @import("std");

/// Upstream samples cap file reads at 100 KiB (`MainDlg.h` of BufferViewer and
/// TextViewer both use `100 * 1024`).
pub const default_limit: usize = 100 * 1024;

/// Reads at most `limit` bytes from the start of `path`.
///
/// The returned slice is owned by the caller and has exactly the bytes read.
/// Its length may be smaller than `limit`, including zero for an empty file.
pub fn readPrefix(io: std.Io, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);

    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var prefix: std.ArrayList(u8) = .empty;
    errdefer prefix.deinit(gpa);

    var chunk: [4096]u8 = undefined;
    while (prefix.items.len < limit) {
        const wanted = @min(chunk.len, limit - prefix.items.len);
        const count = try reader.interface.readSliceShort(chunk[0..wanted]);
        if (count == 0) break;
        try prefix.appendSlice(gpa, chunk[0..count]);
        // `readSliceShort` returns short only when the file reaches EOF.
        if (count < wanted) break;
    }

    return prefix.toOwnedSlice(gpa);
}

test "readPrefix returns bounded exact prefixes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "empty", .data = "" });
    const empty_path = try tmp.dir.realPathFileAlloc(io, "empty", gpa);
    defer gpa.free(empty_path);

    const empty = try readPrefix(io, gpa, empty_path, 8);
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("", empty);

    try tmp.dir.writeFile(io, .{ .sub_path = "sample", .data = "abcdef" });
    const sample_path = try tmp.dir.realPathFileAlloc(io, "sample", gpa);
    defer gpa.free(sample_path);

    const shorter = try readPrefix(io, gpa, sample_path, 8);
    defer gpa.free(shorter);
    try std.testing.expectEqualStrings("abcdef", shorter);

    const exact = try readPrefix(io, gpa, sample_path, 6);
    defer gpa.free(exact);
    try std.testing.expectEqualStrings("abcdef", exact);

    const truncated = try readPrefix(io, gpa, sample_path, 4);
    defer gpa.free(truncated);
    try std.testing.expectEqualStrings("abcd", truncated);

    const none = try readPrefix(io, gpa, sample_path, 0);
    defer gpa.free(none);
    try std.testing.expectEqualStrings("", none);
}
