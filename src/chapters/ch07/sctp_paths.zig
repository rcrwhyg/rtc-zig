//! SCTP heartbeats, primary-path election and PMTU discovery.
//!
//! Heartbeats do double duty: they keep NAT bindings alive and they measure
//! each path's RTT. The primary is the active path with the lowest smoothed
//! RTT; three consecutive probe timeouts retire a path and move the primary
//! (RFC 4960 section 7.2). PMTU discovery then binary-searches the largest
//! datagram that fits, in 4-byte steps because SCTP pads chunks.
//!
//!   rtc-zig run ch07/29_sctp_paths

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const sctp = @import("../../rtc/sctp.zig");
const runtime = @import("../../rtc/sctp_runtime.zig");

const heartbeat_interval_ms: i64 = 5_000;

pub fn run(ctx: Context) !void {
    if (args.flag(ctx.args, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    // --- 1. HEARTBEAT / HEARTBEAT-ACK round trip -------------------------
    const info = "path-1 probe";
    const heartbeat = try sctp.buildHeartbeat(gpa, info);
    defer gpa.free(heartbeat);
    const ack = try sctp.buildHeartbeatAck(gpa, info);
    defer gpa.free(ack);

    const request_info = try sctp.parseHeartbeatInfo(chunkFromBytes(heartbeat));
    const ack_info = try sctp.parseHeartbeatInfo(chunkFromBytes(ack));
    try ctx.stdout.print("heartbeat: {d} B, info \"{s}\" ({d} B), ACK {d} B, echo {s}\n", .{
        heartbeat.len,
        request_info,
        request_info.len,
        ack.len,
        yesNo(std.mem.eql(u8, request_info, ack_info)),
    });

    // --- 2. Three paths, elect the fastest -------------------------------
    var paths = try runtime.PathSet.init(gpa, &[_]u8{ 1, 2, 3 });
    defer paths.deinit();
    try ctx.stdout.print("paths    : 1, 2, 3, initial primary {d}, interval {d} ms\n", .{
        paths.primary_id,
        heartbeat_interval_ms,
    });

    paths.markProbe(1, 0);
    paths.onProbeAck(1, 40, 10);
    paths.markProbe(2, 0);
    paths.onProbeAck(2, 25, 10);
    paths.markProbe(3, 0);
    paths.onProbeAck(3, 90, 10);
    try ctx.stdout.print(
        "rtt      : 1=40 ms, 2=25 ms, 3=90 ms -> primary {d}, timer 1 {d} ms\n",
        .{ paths.primary_id, paths.path(1).?.rto.current_ms },
    );

    // --- 3. Failover after three timeouts --------------------------------
    _ = paths.onProbeTimeout(2, 1_000);
    _ = paths.onProbeTimeout(2, 2_000);
    const failed = paths.onProbeTimeout(2, 3_000);
    try ctx.stdout.print("failover : timeout 3 -> failed {s}, primary {d}, path 2 active {s}\n", .{
        yesNo(failed),
        paths.primary_id,
        yesNo(paths.path(2).?.active),
    });

    // --- 4. Recovery: a heartbeat brings the path back -------------------
    paths.onProbeAck(2, 10, 4_000);
    try ctx.stdout.print("recover  : 10 ms on 2 -> primary {d}, active {s}, failovers {d}\n", .{
        paths.primary_id,
        yesNo(paths.path(2).?.active),
        paths.failovers,
    });

    // --- 5. PMTU binary search per path ----------------------------------
    var probes: u32 = 0;
    while (paths.path(1).?.mtu.nextProbe()) |size| {
        probes += 1;
        paths.path(1).?.mtu.onAck(size);
    }
    const first = paths.path(1).?.mtu;
    try ctx.stdout.print("pmtu 1   : 1280 -> {d} in {d} probes, payload {d} B\n", .{
        first.effective(),
        probes,
        first.payloadLimit(0).?,
    });

    probes = 0;
    while (paths.path(3).?.mtu.nextProbe()) |size| {
        probes += 1;
        // This path really stops at 1448 bytes.
        if (size > 1448) {
            paths.path(3).?.mtu.onLost(size);
        } else {
            paths.path(3).?.mtu.onAck(size);
        }
    }
    const third = paths.path(3).?.mtu;
    try ctx.stdout.print("pmtu 3   : ceiling 1448 -> effective {d} in {d} probes, losses {d}, payload {d} B\n", .{
        third.effective(),
        probes,
        third.losses,
        third.payloadLimit(0).?,
    });
    try ctx.stdout.print("reserved : AUTH costs 28 B -> payload {d} B on path 1\n", .{
        first.payloadLimit(28).?,
    });

    // --- 6. Probe scheduling ---------------------------------------------
    const primary = paths.primary();
    try ctx.stdout.print("schedule : primary {d} due now: {s}, next probe in {d} ms\n", .{
        primary.id,
        yesNo(primary.needsProbe(5_000, heartbeat_interval_ms)),
        @max(@as(i64, 0), primary.last_probe_ms + heartbeat_interval_ms - 5_000),
    });
}

fn chunkFromBytes(bytes: []const u8) sctp.Chunk {
    const length = std.mem.readInt(u16, bytes[2..4], .big);
    return .{
        .kind = bytes[0],
        .flags = bytes[1],
        .value = bytes[4..][0 .. length - sctp.chunk_header_length],
    };
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Exercise SCTP heartbeats, path RTT election, failover and
        \\packetization-layer PMTU discovery.
        \\
        \\Usage:
        \\  rtc-zig run ch07/29_sctp_paths
        \\
    );
}
