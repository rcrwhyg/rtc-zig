//! ICE candidate gathering and connectivity checks (TOC ch07 / 7.3).
//!
//! Builds a controlling agent's candidate set, orders and prunes the
//! checklist, runs simulated checks (including triggered unfreezing), and
//! nominates a pair. The connectivity check itself is a real STUN Binding
//! request with credentials, MESSAGE-INTEGRITY and FINGERPRINT; only the
//! UDP transport is simulated.
//!
//!   rtc-zig run ch07/07_ice

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const stun = @import("../../rtc/stun.zig");
const ice = @import("../../rtc/ice.zig");
const hex = @import("../../common/hex.zig");

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    var local = [_]ice.Candidate{
        try makeCandidate(gpa, .host, .udp, 1, ipv4(.{ 192, 0, 2, 10 }, 5000), 65535, null, null),
        try makeCandidate(gpa, .srflx, .udp, 1, ipv4(.{ 203, 0, 113, 7 }, 6000), 65535, ipv4(.{ 192, 0, 2, 10 }, 5000), ipv4(.{ 203, 0, 113, 50 }, 3478)),
        try makeCandidate(gpa, .host, .udp, 2, ipv4(.{ 192, 0, 2, 10 }, 5001), 65535, null, null),
        try makeCandidate(gpa, .host, .tcp, 1, ipv4(.{ 192, 0, 2, 10 }, 9), 0, null, null),
    };
    // RFC 6544: a TCP candidate always carries tcptype, and only
    // active/passive (or so/so) may pair.
    local[3].tcp_type = .active;
    defer {
        for (&local) |*candidate| candidate.deinit(gpa);
    }

    var remote = [_]ice.Candidate{
        try makeCandidate(gpa, .host, .udp, 1, ipv4(.{ 198, 51, 100, 20 }, 6000), 65535, null, null),
        try makeCandidate(gpa, .host, .udp, 2, ipv4(.{ 198, 51, 100, 20 }, 6001), 65535, null, null),
        try makeCandidate(gpa, .relay, .udp, 1, ipv4(.{ 198, 51, 100, 99 }, 6000), 65535, ipv4(.{ 198, 51, 100, 99 }, 3478), null),
        try makeCandidate(gpa, .host, .tcp, 1, ipv4(.{ 198, 51, 100, 20 }, 9), 0, null, null),
    };
    remote[3].tcp_type = .passive;
    defer {
        for (&remote) |*candidate| candidate.deinit(gpa);
    }

    try ctx.stdout.writeAll("Local candidates:\n");
    for (&local) |*candidate| try printCandidate(ctx, candidate.*);
    try ctx.stdout.writeAll("Remote candidates:\n");
    for (&remote) |*candidate| try printCandidate(ctx, candidate.*);

    var checklist = try ice.Checklist.init(gpa, &local, &remote, true);
    defer checklist.deinit(gpa);

    try ctx.stdout.print("\nPairs after pruning: {d} (waiting {d}, frozen {d})\n", .{
        checklist.pairs.len,
        checklist.countState(.waiting),
        checklist.countState(.frozen),
    });
    try ctx.stdout.writeAll("  priority          local           remote          state\n");
    for (checklist.pairs) |pair| {
        try ctx.stdout.print("  {d}  {s}/{s:<3} c{d}  {s}/{s:<5} c{d}  {s}\n", .{
            pair.priority,
            pair.local.kind.text(),
            pair.local.transport.text(),
            pair.local.component,
            pair.remote.kind.text(),
            pair.remote.transport.text(),
            pair.remote.component,
            stateName(pair.state),
        });
    }

    // Simulated network policy: UDP host pairs work, the relay peer and the
    // TCP pair are unreachable.
    try ctx.stdout.writeAll("\nChecks:\n");
    var nominated: ?*ice.Pair = null;
    while (checklist.next()) |pair| {
        const reachable = pair.local.transport == .udp and pair.remote.kind != .relay;
        if (reachable) {
            checklist.markSucceeded(pair);
            try ctx.stdout.print("  {s}/{s} c{d} -> {s}/{s} c{d}: succeeded\n", .{
                pair.local.kind.text(),
                pair.local.transport.text(),
                pair.local.component,
                pair.remote.kind.text(),
                pair.remote.transport.text(),
                pair.remote.component,
            });
            if (nominated == null) {
                checklist.nominate(pair);
                nominated = pair;
                try ctx.stdout.writeAll("    USE-CANDIDATE sent (controlling agent)\n");
            }
        } else {
            checklist.markFailed(pair);
            try ctx.stdout.print("  {s}/{s} c{d} -> {s}/{s} c{d}: failed\n", .{
                pair.local.kind.text(),
                pair.local.transport.text(),
                pair.local.component,
                pair.remote.kind.text(),
                pair.remote.transport.text(),
                pair.remote.component,
            });
        }
    }

    const selected = checklist.selected() orelse return error.NoSelectedPair;
    try ctx.stdout.print("\nSelected pair: {s}/{s} c{d} -> {s}/{s} c{d}, priority {d}\n", .{
        selected.local.kind.text(),
        selected.local.transport.text(),
        selected.local.component,
        selected.remote.kind.text(),
        selected.remote.transport.text(),
        selected.remote.component,
        selected.priority,
    });
    try ctx.stdout.print("States: succeeded {d}, failed {d}, waiting {d}, frozen {d}\n", .{
        checklist.countState(.succeeded),
        checklist.countState(.failed),
        checklist.countState(.waiting),
        checklist.countState(.frozen),
    });

    // The actual connectivity check on the selected pair.
    const transaction_id = [12]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc };
    const request = try ice.buildCheckRequest(gpa, .{
        .transaction_id = transaction_id,
        .local_ufrag = "Lq1",
        .remote_ufrag = "Rm2",
        .local_priority = selected.local.priority,
        .role = .controlling,
        .tiebreaker = 0x0102_0304_0506_0708,
        .use_candidate = true,
        .remote_password = "remote-pass",
    });
    defer gpa.free(request);

    var parsed = try stun.parse(gpa, request);
    defer parsed.deinit(gpa);
    const check = try ice.parseCheckRequest(&parsed);

    try ctx.stdout.print("\nBinding request: {d} B, integrity {s}, fingerprint {s}\n", .{
        request.len,
        if (stun.verifyIntegrity(request, "remote-pass")) "ok" else "bad",
        if (stun.verifyFingerprint(request)) "ok" else "bad",
    });
    try ctx.stdout.print("  USERNAME {s}, PRIORITY {d}, USE-CANDIDATE {s}, role {s}\n", .{
        check.username,
        check.priority,
        if (check.use_candidate) "yes" else "no",
        if (check.role.? == .controlling) "controlling" else "controlled",
    });

    const mapped = selected.local.address;
    const response = try ice.buildCheckResponse(gpa, transaction_id, mapped, "local-pass");
    defer gpa.free(response);

    var parsed_response = try stun.parse(gpa, response);
    defer parsed_response.deinit(gpa);
    const decoded = try ice.parseCheckResponse(&parsed_response);
    try ctx.stdout.print("Binding response: {d} B, XOR-MAPPED-ADDRESS decodes to ", .{response.len});
    try writeAddress(ctx.stdout, decoded);
    try ctx.stdout.writeByte('\n');

    try ctx.stdout.writeAll("\nBinding request hex:\n");
    try hex.write(ctx.stdout, request, .{ .style = .xxd, .width = 16 });
}

fn makeCandidate(
    gpa: std.mem.Allocator,
    kind: ice.CandidateKind,
    transport: ice.Transport,
    component: u16,
    address: stun.SocketAddress,
    local_preference: u16,
    base: ?stun.SocketAddress,
    server: ?stun.SocketAddress,
) !ice.Candidate {
    const foundation_base = base orelse address;
    return .{
        .foundation = try ice.computeFoundation(gpa, kind, transport, foundation_base, server),
        .component = component,
        .transport = transport,
        .priority = try ice.candidatePriority(kind, local_preference, component),
        .address = address,
        .kind = kind,
        .base_address = base,
    };
}

fn printCandidate(ctx: Context, candidate: ice.Candidate) !void {
    const sdp = try ice.toSdp(ctx.gpa, candidate);
    defer ctx.gpa.free(sdp);
    try ctx.stdout.print("  {s}\n", .{sdp});
}

fn stateName(state: ice.PairState) []const u8 {
    return switch (state) {
        .frozen => "frozen",
        .waiting => "waiting",
        .in_progress => "in-progress",
        .succeeded => "succeeded",
        .failed => "failed",
    };
}

fn ipv4(bytes: [4]u8, port: u16) stun.SocketAddress {
    var address: [16]u8 = @splat(0);
    @memcpy(address[0..4], &bytes);
    return .{ .family = .ipv4, .port = port, .address = address };
}

fn writeAddress(writer: *std.Io.Writer, address: stun.SocketAddress) !void {
    try writer.print("{d}.{d}.{d}.{d}:{d}", .{
        address.address[0],
        address.address[1],
        address.address[2],
        address.address[3],
        address.port,
    });
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Build an ICE checklist, run simulated connectivity checks and print
        \\the selected pair plus a real STUN Binding request.
        \\
        \\Usage:
        \\  rtc-zig run ch07/07_ice
        \\
    );
}
