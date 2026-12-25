//! HelloRTC client lesson (book ch01 / 1.4.4).
//!
//! Start the server in another terminal, then run:
//!   rtc-zig run ch01/04_hello_rtc_client -- --name alice
//!   rtc-zig run ch01/04_hello_rtc_client -- --to 1 --message "hi"
//!
//! The client is synchronous: it sends a fixed sequence and reads the expected
//! replies. This keeps the lesson deterministic and avoids the 0.17.0 Windows
//! limitation around unblocking a read from another thread.

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const hello = @import("../../protocol/hello.zig");
const hello_client = @import("../../protocol/hello_client.zig");

pub fn run(ctx: Context) !void {
    if (args.flag(ctx.args, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(ctx.args, "--host") orelse "127.0.0.1";
    const port = try args.u16Value(ctx.args, "--port", 9000);
    const name = args.value(ctx.args, "--name") orelse "zig-client";
    const message = args.value(ctx.args, "--message") orelse "hello from rtc-zig";
    const to_id = try args.u32Value(ctx.args, "--to", 0);

    var client = try hello_client.Client.connect(ctx.io, ctx.gpa, host, port, 0);
    defer client.close();
    try ctx.stdout.print("connected to {s}:{d}\n", .{ host, port });

    // 1. SETNAME -> reply + CNAME (the server sends CNAME to everyone,
    // including the sender).
    const setname = try hello.encodeSetName(ctx.gpa, name);
    defer ctx.gpa.free(setname);
    try client.send(setname);
    try ctx.stdout.print(">> SETNAME {s}\n", .{name});
    try readAndPrint(&client, ctx.stdout);

    const cname_payload = try client.recv(hello.max_frame_bytes) orelse return error.UnexpectedEof;
    defer ctx.gpa.free(cname_payload);
    const cname = try hello.decodeServer(cname_payload);
    try hello_client.printMessage(ctx.stdout, cname);
    const my_id: u32 = switch (cname) {
        .c_name => |info| info.id,
        else => 0,
    };

    // 2. GETINFO -> one response.
    const getinfo = try hello.encodeGetInfo(ctx.gpa);
    defer ctx.gpa.free(getinfo);
    try client.send(getinfo);
    try ctx.stdout.writeAll(">> GETINFO\n");
    try readAndPrint(&client, ctx.stdout);

    // 3. BROADCAST -> GMSG (sent to all, including us) + reply.
    const broadcast = try hello.encodeBroadcast(ctx.gpa, message);
    defer ctx.gpa.free(broadcast);
    try client.send(broadcast);
    try ctx.stdout.print(">> BROADCAST {s}\n", .{message});
    try readAndPrint(&client, ctx.stdout);
    try readAndPrint(&client, ctx.stdout);

    // 4. Optional direct message.
    if (to_id != 0) {
        const direct = try hello.encodeSendText(ctx.gpa, to_id, message);
        defer ctx.gpa.free(direct);
        try client.send(direct);
        try ctx.stdout.print(">> SENDTEXT to {d}\n", .{to_id});

        // Sending to ourselves produces PMSG before the reply.
        if (to_id == my_id) try readAndPrint(&client, ctx.stdout);
        try readAndPrint(&client, ctx.stdout);
    }

    try ctx.stdout.writeAll("done\n");
}

fn readAndPrint(client: *hello_client.Client, writer: *std.Io.Writer) !void {
    const payload = try client.recv(hello.max_frame_bytes) orelse return error.UnexpectedEof;
    defer client.gpa.free(payload);
    try hello_client.printPayload(writer, payload);
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run the HelloRTC client against a running server.
        \\
        \\Usage:
        \\  rtc-zig run ch01/04_hello_rtc_client [options]
        \\
        \\Options:
        \\  --host <ip>       Server address (default 127.0.0.1)
        \\  --port <n>        Server port (default 9000)
        \\  --name <text>     Name sent with SETNAME (default zig-client)
        \\  --message <text>  Text used for BROADCAST/SENDTEXT
        \\  --to <id>         Also send a direct message to that client id
        \\
    );
}
