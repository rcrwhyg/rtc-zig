//! Zig counterpart of the reference lesson
//! `davidapp/rtcbook/ch01/00_HelloWorld`.
//!
//! The C++ sample is a platform "hello world" project. Here we keep the same
//! role: prove that the toolchain, I/O context and lesson registry all work.

const std = @import("std");
const Context = @import("../context.zig").Context;

pub fn run(ctx: Context) !void {
    try ctx.stdout.print(
        \\Hello, RTC!
        \\  topic source : TOC 1.1-1.2 (project lesson 00)
        \\  zig version  : {s}
        \\  reference    : davidapp/rtcbook/ch01/00_HelloWorld
        \\
    , .{@import("builtin").zig_version_string});
}
