//! HelloRTC server lesson (book ch01 / 1.4.3).
//!
//! Run:
//!   rtc-zig run ch01/03_hello_rtc_server -- --port 9000
//!   rtc-zig run ch01/03_hello_rtc_server -- --port 9000 --seconds 10

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const hello_server = @import("../../protocol/hello_server.zig");

pub fn run(ctx: Context) !void {
    if (args.flag(ctx.args, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(ctx.args, "--host") orelse "0.0.0.0";
    const port = try args.u16Value(ctx.args, "--port", 9000);
    const seconds = try args.u64Value(ctx.args, "--seconds", 0);

    var server = try hello_server.Server.init(ctx.io, ctx.gpa, .{ .host = host, .port = port });
    defer server.deinit();
    try server.start();

    try ctx.stdout.print("HelloRTC server listening on {s}:{d}\n", .{ host, server.port() });
    try ctx.stdout.writeAll("Press Ctrl+C to stop");
    if (seconds > 0) try ctx.stdout.print(" (auto-stop in {d}s)", .{seconds});
    try ctx.stdout.writeAll("\n");
    try ctx.stdout.flush();

    if (seconds == 0) {
        while (true) {
            ctx.io.sleep(.fromSeconds(1), .awake) catch break;
        }
    } else {
        ctx.io.sleep(.fromSeconds(@intCast(seconds)), .awake) catch {};
    }

    if (server.activeCount() != 0) {
        try ctx.stdout.print(
            "{d} client(s) still connected; waiting for them to disconnect (Ctrl+C to force quit)...\n",
            .{server.activeCount()},
        );
    }
    try ctx.stdout.writeAll("Stopping server...\n");
    try ctx.stdout.flush();
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run the HelloRTC server.
        \\
        \\Usage:
        \\  rtc-zig run ch01/03_hello_rtc_server [options]
        \\
        \\Options:
        \\  --host <ip>     Bind address (default 0.0.0.0)
        \\  --port <n>      Listen port (default 9000)
        \\  --seconds <n>   Stop after n seconds, 0 waits forever (default 0)
        \\
    );
}
