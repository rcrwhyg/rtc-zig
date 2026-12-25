//! Tiny argument parser for lessons.
//!
//! Lessons receive only the arguments after `rtc-zig run <lesson>`, so a full
//! CLI library would be overkill. Supported forms are `--name value` and
//! `--flag`.

const std = @import("std");

pub fn value(args: []const []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], name)) return args[i + 1];
    }
    return null;
}

pub fn flag(args: []const []const u8, name: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, name)) return true;
    }
    return false;
}

pub fn u16Value(args: []const []const u8, name: []const u8, default: u16) !u16 {
    const text = value(args, name) orelse return default;
    return std.fmt.parseInt(u16, text, 10);
}

pub fn u32Value(args: []const []const u8, name: []const u8, default: u32) !u32 {
    const text = value(args, name) orelse return default;
    return std.fmt.parseInt(u32, text, 10);
}

pub fn u64Value(args: []const []const u8, name: []const u8, default: u64) !u64 {
    const text = value(args, name) orelse return default;
    return std.fmt.parseInt(u64, text, 10);
}

test "value and flag" {
    const args = [_][]const u8{ "--port", "9000", "--verbose" };
    try std.testing.expectEqualStrings("9000", value(args[0..], "--port").?);
    try std.testing.expect(value(args[0..], "--missing") == null);
    try std.testing.expect(flag(args[0..], "--verbose"));
    try std.testing.expect(!flag(args[0..], "--quiet"));
    try std.testing.expectEqual(@as(u16, 9000), try u16Value(args[0..], "--port", 1));
}
