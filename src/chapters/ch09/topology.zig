//! Mesh, SFU and MCU cost comparison (TOC ch09 / 9.1-9.3, project model).
//!
//! For N participants at a fixed video bitrate, the lesson computes the
//! per-client uplink, total server bandwidth and a server CPU proxy for each
//! topology, then derives how many participants a 4 Mbit/s uplink can support.
//!
//!   rtc-zig run ch09/02_topology

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");

const bitrate_mbps: f64 = 1.5;
const uplink_mbps: f64 = 4.0;
const min_participants: usize = 2;
const max_participants: usize = 8;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    try ctx.stdout.print("video {d:.1} Mbit/s per stream, client uplink budget {d:.1} Mbit/s\n\n", .{
        bitrate_mbps,
        uplink_mbps,
    });

    try ctx.stdout.writeAll(
        "N   mesh uplink   sfu uplink   sfu server   mcu server   mcu cpu\n" ++
            "    per client    per client   bandwidth    bandwidth    (N dec + N enc)\n",
    );

    for (min_participants..max_participants + 1) |n| {
        const participants = @as(f64, @floatFromInt(n));
        const mesh_uplink = (participants - 1) * bitrate_mbps;
        const sfu_uplink = bitrate_mbps;
        const sfu_server = participants * (participants - 1) * bitrate_mbps;
        const mcu_server = 2 * participants * bitrate_mbps;
        const cpu_units = 2 * n;

        try ctx.stdout.print(
            "{d}   {d:.1} Mbit/s   {d:.1} Mbit/s   {d:.1} Mbit/s   {d:.1} Mbit/s   {d}\n",
            .{ n, mesh_uplink, sfu_uplink, sfu_server, mcu_server, cpu_units },
        );
    }

    const mesh_peers = maxMeshPeers(uplink_mbps, bitrate_mbps);
    try ctx.stdout.print(
        "\nWith a {d:.1} Mbit/s uplink: mesh supports at most {d} remote peers ({d} participants); SFU needs one {d:.1} Mbit/s uplink for any N.\n",
        .{ uplink_mbps, mesh_peers, mesh_peers + 1, bitrate_mbps },
    );
    try ctx.stdout.writeAll(
        "Mesh traffic grows as N^2; SFU moves the fan-out to the server; MCU trades server CPU for client bandwidth.\n",
    );
}

fn maxMeshPeers(budget_mbps: f64, stream_mbps: f64) usize {
    // (N-1) streams must fit the uplink.
    const peers = @floor(budget_mbps / stream_mbps);
    return @as(usize, @intFromFloat(peers));
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Print per-client uplink, server bandwidth and CPU proxy for mesh,
        \\SFU and MCU topologies.
        \\
        \\Usage:
        \\  rtc-zig run ch09/02_topology
        \\
    );
}
