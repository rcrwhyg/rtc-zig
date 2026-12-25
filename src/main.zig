//! Command-line entry point.
//!
//! Usage:
//!   rtc-zig                 list lessons (same as `list`)
//!   rtc-zig list            list lessons
//!   rtc-zig run <name>      run one lesson
//!   rtc-zig about           print project information

const std = @import("std");
const rtc = @import("rtc_zig");

const Context = rtc.chapters.context.Context;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    // Stdout is buffered; every return path below must flush it.
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    var ctx: Context = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = init.io,
        .stdout = out,
    };

    if (args.len <= 1) {
        try printUsage(out);
        try out.flush();
        return;
    }

    const command = args[1];
    if (std.mem.eql(u8, command, "list")) {
        try rtc.chapters.registry.list(out);
        try out.writeAll("\nRun one with: rtc-zig run <name>\n");
    } else if (std.mem.eql(u8, command, "run")) {
        if (args.len < 3) {
            try out.writeAll("Missing lesson name.\n\n");
            try printUsage(out);
        } else if (rtc.chapters.registry.find(args[2])) |lesson| {
            try out.print("== {s} ==\n", .{lesson.title});
            try out.flush();
            ctx.args = args[3..];
            try lesson.run(ctx);
        } else {
            try out.print("Unknown lesson: {s}\n\n", .{args[2]});
            try printUsage(out);
        }
    } else if (std.mem.eql(u8, command, "about")) {
        try printAbout(out);
    } else if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try printUsage(out);
    } else {
        try out.print("Unknown command: {s}\n\n", .{command});
        try printUsage(out);
    }

    try out.flush();
}

fn printUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\rtc-zig - Zig lessons for "RTC Programming: Real-Time Audio/Video Guide"
        \\
        \\Usage:
        \\  rtc-zig list           List lessons
        \\  rtc-zig run <name>     Run a lesson
        \\  rtc-zig about          Project information
        \\  rtc-zig help           Show this help
        \\
    );
}

fn printAbout(writer: *std.Io.Writer) !void {
    try writer.print(
        \\rtc-zig
        \\  A Zig 0.17 port of the rtcbook sample code.
        \\  Book   : RTC Programming: Real-Time Audio/Video Guide (Dai Wei, 2024)
        \\  Reference: https://github.com/davidapp/rtcbook (MIT)
        \\  Zig    : {s}
        \\
        \\  Common modules live in src/common, lessons in src/chapters,
        \\  and the knowledge base in doc/.
        \\
    , .{@import("builtin").zig_version_string});
}
