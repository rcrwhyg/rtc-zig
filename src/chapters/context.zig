//! Runtime context passed to every chapter lesson.

const std = @import("std");

pub const Context = struct {
    /// General-purpose allocator for temporary allocations. Thread-safe.
    gpa: std.mem.Allocator,
    /// Process-lifetime arena for values that never need freeing.
    arena: std.mem.Allocator,
    /// The I/O implementation supplied by `std.process.Init`.
    io: std.Io,
    /// Buffered stdout writer. The CLI flushes it after the lesson returns.
    stdout: *std.Io.Writer,
    /// Arguments after `rtc-zig run <lesson>`, e.g. `--port 9000`.
    args: []const []const u8 = &.{},
};
