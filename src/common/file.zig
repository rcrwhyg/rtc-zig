//! File helpers shared by lessons.
//!
//! Lessons usually want a bounded prefix of a file rather than all of it, so
//! `readFileAlloc` (which fails when the file exceeds the limit) is not the
//! right tool. `readPrefix` reads at most `limit` bytes and shrinks the buffer
//! to what was actually read.

const std = @import("std");

/// Upstream samples cap file reads at 100 KiB (`MainDlg.h` of BufferViewer and
/// TextViewer both use `100 * 1024`).
pub const default_limit: usize = 100 * 1024;

/// Reads at most `limit` bytes from the start of `path`.
///
/// The returned slice is owned by the caller. Its length may be smaller than
/// `limit`, including zero for an empty file.
pub fn readPrefix(io: std.Io, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);

    const buffer = try gpa.alloc(u8, limit);
    errdefer gpa.free(buffer);

    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var filled: usize = 0;
    while (filled < buffer.len) {
        const count = try reader.interface.readSliceShort(buffer[filled..]);
        if (count == 0) break;
        filled += count;
    }

    if (filled == buffer.len) return buffer;
    return gpa.realloc(buffer, filled);
}
