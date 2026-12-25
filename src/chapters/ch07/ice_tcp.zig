//! ICE-TCP (RFC 6544): pairing rules, a passive listener, and STUN carried
//! over the RFC 4571 framing shim.
//!
//!   1. print the legal TCP combinations (only active/passive and so/so);
//!   2. B listens on a passive host candidate and encodes it in SDP; A's
//!      active candidate uses port 9, as RFC 6544 section 4.5 requires;
//!   3. the priorities follow section 4.2 (direction-pref 6 for active,
//!      4 for passive) and reproduce the RFC's example values;
//!   4. A's checklist keeps the active/passive pair, B's checklist is empty:
//!      the passive side answers checks but never sends them;
//!   5. A connects, sends a Binding request in a 16-bit length-prefixed
//!      frame, and B answers with XOR-MAPPED-ADDRESS.
//!
//!   rtc-zig run ch07/25_ice_tcp
//!   rtc-zig run ch07/25_ice_tcp -- --host 127.0.0.1

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const stun = @import("../../rtc/stun.zig");
const ice = @import("../../rtc/ice.zig");

/// RFC 6544 section 4.2: local preference = (2^13)*direction-pref + other-pref.
const active_local_preference: u16 = 6 * 8192 + 8191;
const passive_local_preference: u16 = 4 * 8192 + 8191;

const active_ufrag = "aZ9k";
const active_password = "activePassword0123456789";
const passive_ufrag = "pW4m";
const passive_password = "passivePassword0123456789";

const active_tiebreaker: u64 = 0x3333_3333_3333_3333;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(argv, "--host") orelse "127.0.0.1";
    const gpa = ctx.gpa;

    try ctx.stdout.writeAll("RFC 6544 section 6.2 pairing matrix:\n");
    const tcp_types = [_]ice.TcpType{ .active, .passive, .so };
    for (tcp_types) |local_type| {
        for (tcp_types) |remote_type| {
            try ctx.stdout.print("  {s:<7} + {s:<7}: {s}\n", .{
                local_type.text(),
                remote_type.text(),
                if (ice.tcpPairingAllowed(local_type, remote_type)) "pair" else "skip",
            });
        }
    }

    // --- B: passive candidate backed by a real listener -------------------
    var bind_address = try net.parseAddress(host, 0);
    var listener = try bind_address.listen(ctx.io, .{});
    defer listener.deinit(ctx.io);
    const listen_port = listener.socket.address.getPort();

    var passive_candidate = try makeTcpCandidate(
        gpa,
        try socketAddress(host, listen_port),
        .passive,
        passive_local_preference,
    );
    defer passive_candidate.deinit(gpa);

    // RFC 6544 section 4.5: an active candidate always advertises port 9.
    var active_candidate = try makeTcpCandidate(
        gpa,
        try socketAddress(host, 9),
        .active,
        active_local_preference,
    );
    defer active_candidate.deinit(gpa);

    try ctx.stdout.print("\nlisten  : B passive TCP {s}:{d}\n", .{ host, listen_port });
    try printSdp(ctx, "A active ", active_candidate);
    try printSdp(ctx, "B passive", passive_candidate);
    try ctx.stdout.print(
        "priority: active {d} (dir 6), passive {d} (dir 4)\n",
        .{ active_candidate.priority, passive_candidate.priority },
    );

    // --- Checklists ------------------------------------------------------
    var active_local = [_]ice.Candidate{active_candidate};
    var passive_remote = [_]ice.Candidate{passive_candidate};
    var active_checklist = try ice.Checklist.init(gpa, &active_local, &passive_remote, true);
    defer active_checklist.deinit(gpa);

    // The passive side keeps the candidate for answering, but not as a check.
    var passive_checklist = try ice.Checklist.init(gpa, &passive_remote, &active_local, false);
    defer passive_checklist.deinit(gpa);

    try ctx.stdout.print(
        "checklist: A (active) {d} pair(s), B (passive) {d} pair(s)\n",
        .{ active_checklist.pairs.len, passive_checklist.pairs.len },
    );
    const pair = active_checklist.next() orelse return error.NoPair;

    // --- Connection, then the STUN check over the shim --------------------
    var active_stream = try net.connect(ctx.io, host, listen_port, 0);
    defer active_stream.close(ctx.io);
    var passive_stream = try listener.accept(ctx.io);
    defer passive_stream.close(ctx.io);
    try ctx.stdout.print("connect : A -> B established on {s}:{d}\n", .{ host, listen_port });

    var transaction_id: [12]u8 = undefined;
    ctx.io.random(&transaction_id);
    const request = try ice.buildCheckRequest(gpa, .{
        .transaction_id = transaction_id,
        .local_ufrag = active_ufrag,
        .remote_ufrag = passive_ufrag,
        .local_priority = active_candidate.priority,
        .role = .controlling,
        .tiebreaker = active_tiebreaker,
        .use_candidate = true,
        .remote_password = passive_password,
    });
    defer gpa.free(request);

    try net.writeRfc4571Frame(ctx.io, active_stream, request);
    try ctx.stdout.print("framing : RFC 4571, {d} B STUN in a {d} B frame\n", .{
        request.len,
        request.len + 2,
    });

    var request_buffer: [2048]u8 = undefined;
    const received = try net.readRfc4571Frame(ctx.io, &passive_stream, &request_buffer);

    var parsed = try stun.parse(gpa, received);
    defer parsed.deinit(gpa);
    const check = try ice.parseCheckRequest(&parsed);
    try ctx.stdout.print("stun    : USERNAME {s}, MI {s}, USE-CANDIDATE {s}\n", .{
        check.username,
        yesNo(stun.verifyIntegrity(received, passive_password)),
        yesNo(check.use_candidate),
    });
    if (!ice.usernameMatches(check.username, passive_ufrag, active_ufrag)) {
        return error.InvalidUsername;
    }

    // The accepted socket's address is the peer's address: the mapped address
    // that a passive agent reports is the source of the TCP connection.
    const mapped = toStunAddress(passive_stream.socket.address);
    const response = try ice.buildCheckResponse(gpa, parsed.transaction_id, mapped, passive_password);
    defer gpa.free(response);
    try net.writeRfc4571Frame(ctx.io, passive_stream, response);

    var response_buffer: [2048]u8 = undefined;
    const reply = try net.readRfc4571Frame(ctx.io, &active_stream, &response_buffer);

    var reply_parsed = try stun.parse(gpa, reply);
    defer reply_parsed.deinit(gpa);
    const decoded = try ice.parseCheckResponse(&reply_parsed);
    try ctx.stdout.print(
        "response: XOR-MAPPED {d}.{d}.{d}.{d}:{d}, MI {s}, FP {s}\n",
        .{
            decoded.address[0],
            decoded.address[1],
            decoded.address[2],
            decoded.address[3],
            decoded.port,
            yesNo(stun.verifyIntegrity(reply, passive_password)),
            yesNo(stun.verifyFingerprint(reply)),
        },
    );
    try ctx.stdout.print(
        \\          a successful check adds a peer-reflexive remote candidate
        \\          for {d}.{d}.{d}.{d}:{d}
        \\
    , .{
        decoded.address[0],
        decoded.address[1],
        decoded.address[2],
        decoded.address[3],
        decoded.port,
    });

    active_checklist.markSucceeded(pair);
    active_checklist.nominate(pair);
    const selected = active_checklist.selected() orelse return error.NoSelectedPair;
    try ctx.stdout.print("selected: {s}/{s} c{d} -> {s}/{s} c{d}, priority {d}\n", .{
        selected.local.kind.text(),
        selected.local.tcp_type.?.text(),
        selected.local.component,
        selected.remote.kind.text(),
        selected.remote.tcp_type.?.text(),
        selected.remote.component,
        selected.priority,
    });
    try ctx.stdout.writeAll("          B never sends a check: passive pairs are pruned\n");
}

fn makeTcpCandidate(
    gpa: std.mem.Allocator,
    address: stun.SocketAddress,
    tcp_type: ice.TcpType,
    local_preference: u16,
) !ice.Candidate {
    return .{
        .foundation = try ice.computeFoundation(gpa, .host, .tcp, address, null),
        .component = 1,
        .transport = .tcp,
        .priority = try ice.candidatePriority(.host, local_preference, 1),
        .address = address,
        .kind = .host,
        .tcp_type = tcp_type,
    };
}

fn printSdp(ctx: Context, label: []const u8, candidate: ice.Candidate) !void {
    const sdp = try ice.toSdp(ctx.gpa, candidate);
    defer ctx.gpa.free(sdp);
    try ctx.stdout.print("candidate: {s} {s}\n", .{ label, sdp });
}

fn socketAddress(host: []const u8, port: u16) !stun.SocketAddress {
    const parsed = try net.parseAddress(host, port);
    return toStunAddress(parsed);
}

fn toStunAddress(address: net.IpAddress) stun.SocketAddress {
    var out = stun.SocketAddress{
        .family = .ipv4,
        .port = address.getPort(),
        .address = @splat(0),
    };
    switch (address) {
        .ip4 => |ip| {
            out.family = .ipv4;
            out.address[0..4].* = ip.bytes;
        },
        .ip6 => |ip| {
            out.family = .ipv6;
            out.address = ip.bytes;
        },
    }
    return out;
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run ICE-TCP over loopback: pairing rules, active/passive priorities,
        \\a passive listener, and STUN inside RFC 4571 frames.
        \\
        \\Usage:
        \\  rtc-zig run ch07/25_ice_tcp [options]
        \\
        \\Options:
        \\  --host <ip>   Bind and connect address (default 127.0.0.1)
        \\
    );
}

test "RFC 6544 example priorities are reproduced" {
    try std.testing.expectEqual(@as(u32, 2128609279), try ice.candidatePriority(.host, active_local_preference, 1));
    try std.testing.expectEqual(@as(u32, 2124414975), try ice.candidatePriority(.host, passive_local_preference, 1));
}
