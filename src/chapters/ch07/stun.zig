//! STUN message round trip (book ch07 / 7.3.1).
//!
//! Builds a Binding Request, parses it, builds a Binding Success Response with
//! an XOR-MAPPED-ADDRESS, then decodes the response. No network is used; the
//! lesson demonstrates the wire format that ICE checks rely on.
//!
//!   rtc-zig run ch07/03_stun
//!   rtc-zig run ch07/03_stun -- --file request.bin

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const stun = @import("../../rtc/stun.zig");
const hex = @import("../../common/hex.zig");

const transaction_id = [12]u8{
    0x01, 0x23, 0x45, 0x67, 0x89, 0xab,
    0xcd, 0xef, 0x10, 0x32, 0x54, 0x76,
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    if (args.value(argv, "--file")) |path| {
        return inspectFile(ctx, path);
    }

    const username = "alice";
    const priority = [4]u8{ 0x00, 0x00, 0x00, 0x1e };
    const request_attributes = [_]stun.AttributeInput{
        .{ .kind = stun.attribute_kind.username, .value = username },
        .{ .kind = stun.attribute_kind.priority, .value = &priority },
    };

    const request = try stun.build(
        ctx.gpa,
        stun.method.binding,
        .request,
        transaction_id,
        &request_attributes,
    );
    defer ctx.gpa.free(request);

    try printMessage(ctx, "request", request);

    const mapped = stun.SocketAddress{
        .family = .ipv4,
        .port = 54_321,
        .address = .{ 203, 0, 113, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    };
    var value_buffer: [20]u8 = undefined;
    const value = stun.writeAddressValue(mapped, transaction_id, true, &value_buffer);

    const response_attributes = [_]stun.AttributeInput{
        .{ .kind = stun.attribute_kind.xor_mapped_address, .value = value },
        .{ .kind = stun.attribute_kind.software, .value = "rtc-zig" },
    };
    const response = try stun.build(
        ctx.gpa,
        stun.method.binding,
        .success_response,
        transaction_id,
        &response_attributes,
    );
    defer ctx.gpa.free(response);

    try printMessage(ctx, "response", response);

    var parsed = try stun.parse(ctx.gpa, response);
    defer parsed.deinit(ctx.gpa);
    const address_value = parsed.attribute(stun.attribute_kind.xor_mapped_address).?;
    const decoded = try stun.parseAddress(address_value, parsed.transaction_id, true);

    try ctx.stdout.writeAll("\nXOR-MAPPED-ADDRESS:\n");
    try printAddress(ctx, decoded);

    if (args.value(argv, "--out")) |out| {
        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out, .data = response }) catch |err| {
            try ctx.stdout.print("cannot write '{s}': {s}\n", .{ out, @errorName(err) });
            return;
        };
        try ctx.stdout.print("wrote  : {s} ({d} bytes)\n", .{ out, response.len });
    }
}

fn inspectFile(ctx: Context, path: []const u8) !void {
    const data = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        path,
        ctx.gpa,
        .limited(1024 * 1024),
    ) catch |err| {
        try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return;
    };
    defer ctx.gpa.free(data);

    var parsed = stun.parse(ctx.gpa, data) catch |err| {
        try ctx.stdout.print("not a STUN message: {s}\n", .{@errorName(err)});
        return;
    };
    defer parsed.deinit(ctx.gpa);

    try ctx.stdout.print("file    : {s} ({d} bytes)\n", .{ path, data.len });
    try printParsed(ctx, &parsed);

    if (parsed.attribute(stun.attribute_kind.xor_mapped_address)) |value| {
        const address = stun.parseAddress(value, parsed.transaction_id, true) catch |err| {
            try ctx.stdout.print("bad XOR-MAPPED-ADDRESS: {s}\n", .{@errorName(err)});
            return;
        };
        try ctx.stdout.writeAll("\nXOR-MAPPED-ADDRESS:\n");
        try printAddress(ctx, address);
    } else if (parsed.attribute(stun.attribute_kind.mapped_address)) |value| {
        const address = stun.parseAddress(value, parsed.transaction_id, false) catch |err| {
            try ctx.stdout.print("bad MAPPED-ADDRESS: {s}\n", .{@errorName(err)});
            return;
        };
        try ctx.stdout.writeAll("\nMAPPED-ADDRESS:\n");
        try printAddress(ctx, address);
    }
}

fn printMessage(ctx: Context, label: []const u8, message: []const u8) !void {
    var parsed = stun.parse(ctx.gpa, message) catch |err| {
        try ctx.stdout.print("{s}: cannot parse: {s}\n", .{ label, @errorName(err) });
        return;
    };
    defer parsed.deinit(ctx.gpa);

    try ctx.stdout.print("\n{s} ({d} bytes):\n", .{ label, message.len });
    try printParsed(ctx, &parsed);
    try ctx.stdout.writeAll("hex     :\n");
    try hex.write(ctx.stdout, message, .{ .style = .xxd, .width = 16 });
}

fn printParsed(ctx: Context, parsed: *const stun.Message) !void {
    try ctx.stdout.print("  method  : 0x{x:0>3} ({s})\n", .{
        parsed.method,
        methodName(parsed.method),
    });
    try ctx.stdout.print("  class   : {s}\n", .{@tagName(parsed.class)});
    try ctx.stdout.writeAll("  txid    : ");
    for (parsed.transaction_id) |byte| try ctx.stdout.print("{x:0>2}", .{byte});
    try ctx.stdout.writeByte('\n');
    try ctx.stdout.print("  attrs   : {d}\n", .{parsed.attributes.len});
    for (parsed.attributes) |attr| {
        try ctx.stdout.print("    {s} (0x{x:0>4}), {d} bytes\n", .{
            attributeName(attr.kind),
            attr.kind,
            attr.value.len,
        });
    }
}

fn printAddress(ctx: Context, address: stun.SocketAddress) !void {
    switch (address.family) {
        .ipv4 => try ctx.stdout.print(
            "  {d}.{d}.{d}.{d}:{d}\n",
            .{
                address.address[0],
                address.address[1],
                address.address[2],
                address.address[3],
                address.port,
            },
        ),
        .ipv6 => {
            try ctx.stdout.writeAll("  [");
            var i: usize = 0;
            while (i < 8) : (i += 1) {
                if (i > 0) try ctx.stdout.writeByte(':');
                const group = (@as(u16, address.address[i * 2]) << 8) |
                    @as(u16, address.address[i * 2 + 1]);
                try ctx.stdout.print("{x}", .{group});
            }
            try ctx.stdout.print("]:{d}\n", .{address.port});
        },
    }
}

fn methodName(raw_method: u16) []const u8 {
    return switch (raw_method) {
        stun.method.binding => "binding",
        stun.method.allocate => "allocate",
        stun.method.refresh => "refresh",
        stun.method.create_permission => "create-permission",
        stun.method.channel_bind => "channel-bind",
        else => "unknown",
    };
}

fn attributeName(kind: u16) []const u8 {
    return switch (kind) {
        stun.attribute_kind.mapped_address => "MAPPED-ADDRESS",
        stun.attribute_kind.username => "USERNAME",
        stun.attribute_kind.message_integrity => "MESSAGE-INTEGRITY",
        stun.attribute_kind.error_code => "ERROR-CODE",
        stun.attribute_kind.realm => "REALM",
        stun.attribute_kind.nonce => "NONCE",
        stun.attribute_kind.xor_mapped_address => "XOR-MAPPED-ADDRESS",
        stun.attribute_kind.priority => "PRIORITY",
        stun.attribute_kind.use_candidate => "USE-CANDIDATE",
        stun.attribute_kind.software => "SOFTWARE",
        stun.attribute_kind.fingerprint => "FINGERPRINT",
        stun.attribute_kind.ice_controlled => "ICE-CONTROLLED",
        stun.attribute_kind.ice_controlling => "ICE-CONTROLLING",
        else => "UNKNOWN",
    };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Build and parse STUN binding messages.
        \\
        \\Usage:
        \\  rtc-zig run ch07/03_stun [options]
        \\
        \\Options:
        \\  --file <path>   Parse a binary STUN message instead of building one
        \\  --out <path>    Write the generated success response
        \\
    );
}
