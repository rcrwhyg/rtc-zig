//! Entry point for the first lesson in the book, `ch01/00_HelloWorld`.
//!
//! The C++ sample is a platform "hello world" project. Here we keep the same
//! role: prove that the toolchain, I/O context and lesson registry all work.

const std = @import("std");
const Context = @import("../context.zig").Context;

pub fn run(ctx: Context) !void {
    try ctx.stdout.print(
        \\Hello, RTC!
        \\  book chapter : 1.1 / 1.2 - information, bits and bytes
        \\  zig version  : {s}
        \\  reference    : davidapp/rtcbook/ch01/00_HelloWorld
        \\
    , .{@import("builtin").zig_version_string});
}
