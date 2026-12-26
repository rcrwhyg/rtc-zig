//! ICE over real UDP: role conflict, nomination and consent freshness.
//!
//! `ch07/07_ice` runs the checklist synchronously and only simulates the
//! transport. This lesson uses two real sockets on 127.0.0.1 and performs the
//! scripted exchange that matters for a live connection:
//!
//!   1. both agents start in the controlling role (a deliberate conflict);
//!   2. the agent with the higher tiebreaker answers 487 Role Conflict and the
//!      other switches to controlled and retries;
//!   3. the check succeeds with XOR-MAPPED-ADDRESS, MESSAGE-INTEGRITY and
//!      FINGERPRINT;
//!   4. the controlling agent nominates with USE-CANDIDATE;
//!   5. consent checks run every 20 ms, then stop and expire (RFC 7675);
//!   6. a flipped integrity or fingerprint byte is rejected.
//!
//!   rtc-zig run ch07/21_ice_udp
//!   rtc-zig run ch07/21_ice_udp -- --host 127.0.0.1

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const net = @import("../../common/net.zig");
const time = @import("../../common/time.zig");
const stun = @import("../../rtc/stun.zig");
const ice = @import("../../rtc/ice.zig");

const a_ufrag = "aaaa";
const a_password = "a-secret";
const b_ufrag = "bbbb";
const b_password = "b-secret";
const a_tiebreaker: u64 = 0x1111_1111_1111_1111;
const b_tiebreaker: u64 = 0x2222_2222_2222_2222;

const consent_interval_ms: i64 = 20;
const consent_expiry_ms: i64 = 100;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const host = args.value(argv, "--host") orelse "127.0.0.1";

    var agent_a = try net.bindUdp(ctx.io, host, 0);
    defer agent_a.close(ctx.io);
    var agent_b = try net.bindUdp(ctx.io, host, 0);
    defer agent_b.close(ctx.io);

    const port_a = agent_a.address.getPort();
    const port_b = agent_b.address.getPort();

    try ctx.stdout.print("link   : A {s}:{d}, B {s}:{d}\n", .{ host, port_a, host, port_b });
    try ctx.stdout.print(
        "roles  : both controlling (A tb {x}, B tb {x})\n",
        .{ a_tiebreaker, b_tiebreaker },
    );

    var buffer: [2048]u8 = undefined;

    // --- 1. A checks B while both are controlling ------------------------
    var tid: [12]u8 = undefined;
    ctx.io.random(&tid);
    const first_check = try ice.buildCheckRequest(ctx.gpa, .{
        .transaction_id = tid,
        .local_ufrag = a_ufrag,
        .remote_ufrag = b_ufrag,
        .local_priority = try ice.candidatePriority(.host, 65535, 1),
        .role = .controlling,
        .tiebreaker = a_tiebreaker,
        .remote_password = b_password,
    });
    defer ctx.gpa.free(first_check);

    try ctx.stdout.print("check  : A -> B controlling, {d} B, MI+FP ok: {s}\n", .{
        first_check.len,
        yesNo(stun.verifyIntegrity(first_check, b_password) and stun.verifyFingerprint(first_check)),
    });
    try net.sendDatagram(ctx.io, &agent_a, host, port_b, first_check);

    const at_b = try net.receiveDatagram(ctx.io, &agent_b, &buffer);
    try ctx.stdout.print("verify : B checks MI {s}, FP {s}\n", .{
        yesNo(stun.verifyIntegrity(at_b.data, b_password)),
        yesNo(stun.verifyFingerprint(at_b.data)),
    });

    var parsed = try stun.parse(ctx.gpa, at_b.data);
    defer parsed.deinit(ctx.gpa);
    const request = try ice.parseCheckRequest(&parsed);

    // B has the higher tiebreaker, so B wins and A must switch roles.
    const conflict = ice.resolveRoleConflict(.controlling, b_tiebreaker, request.role, request.tiebreaker);
    try ctx.stdout.print(
        "conflict: A says controlling tb {x}; decision {s}\n",
        .{ request.tiebreaker orelse 0, @tagName(conflict) },
    );

    const conflict_response = try ice.buildRoleConflictResponse(
        ctx.gpa,
        parsed.transaction_id,
        b_password,
    );
    defer ctx.gpa.free(conflict_response);
    try net.sendDatagram(ctx.io, &agent_b, host, port_a, conflict_response);

    const at_a = try net.receiveDatagram(ctx.io, &agent_a, &buffer);
    var error_message = try stun.parse(ctx.gpa, at_a.data);
    defer error_message.deinit(ctx.gpa);
    const error_value = error_message.attribute(stun.attribute_kind.error_code) orelse
        return error.InvalidAttribute;
    const error_code = std.mem.readInt(u32, error_value[0..4], .big);
    try ctx.stdout.print(
        "487    : class {d}, number {d}, MI ok: {s}\n",
        .{
            (error_code >> 8) & 0x7,
            error_code & 0xff,
            yesNo(stun.verifyIntegrity(at_a.data, b_password)),
        },
    );

    // --- 2. Retry as controlled ------------------------------------------
    var retry_tid: [12]u8 = undefined;
    ctx.io.random(&retry_tid);
    const retry = try ice.buildCheckRequest(ctx.gpa, .{
        .transaction_id = retry_tid,
        .local_ufrag = a_ufrag,
        .remote_ufrag = b_ufrag,
        .local_priority = try ice.candidatePriority(.host, 65535, 1),
        .role = .controlled,
        .tiebreaker = a_tiebreaker,
        .remote_password = b_password,
    });
    defer ctx.gpa.free(retry);
    try net.sendDatagram(ctx.io, &agent_a, host, port_b, retry);

    const retry_at_b = try net.receiveDatagram(ctx.io, &agent_b, &buffer);
    var retry_message = try stun.parse(ctx.gpa, retry_at_b.data);
    defer retry_message.deinit(ctx.gpa);
    const retry_request = try ice.parseCheckRequest(&retry_message);
    try ctx.stdout.print(
        "retry  : A now {s}, conflict {s}\n",
        .{ @tagName(retry_request.role orelse .controlled), @tagName(ice.resolveRoleConflict(.controlling, b_tiebreaker, retry_request.role, retry_request.tiebreaker)) },
    );

    const success = try ice.buildCheckResponse(
        ctx.gpa,
        retry_message.transaction_id,
        toStunAddress(retry_at_b.from),
        b_password,
    );
    defer ctx.gpa.free(success);
    try net.sendDatagram(ctx.io, &agent_b, host, port_a, success);

    const success_at_a = try net.receiveDatagram(ctx.io, &agent_a, &buffer);
    var success_message = try stun.parse(ctx.gpa, success_at_a.data);
    defer success_message.deinit(ctx.gpa);
    const mapped = try ice.parseCheckResponse(&success_message);
    try ctx.stdout.print(
        "result : check succeeded, A sees {d}.{d}.{d}.{d}:{d}, MI {s}, FP {s}\n",
        .{
            mapped.address[0],
            mapped.address[1],
            mapped.address[2],
            mapped.address[3],
            mapped.port,
            yesNo(stun.verifyIntegrity(success_at_a.data, b_password)),
            yesNo(stun.verifyFingerprint(success_at_a.data)),
        },
    );

    // --- 3. Nomination: B is controlling and uses USE-CANDIDATE ----------
    var nominate_tid: [12]u8 = undefined;
    ctx.io.random(&nominate_tid);
    const nominate = try ice.buildCheckRequest(ctx.gpa, .{
        .transaction_id = nominate_tid,
        .local_ufrag = b_ufrag,
        .remote_ufrag = a_ufrag,
        .local_priority = try ice.candidatePriority(.host, 65535, 1),
        .role = .controlling,
        .tiebreaker = b_tiebreaker,
        .use_candidate = true,
        .remote_password = a_password,
    });
    defer ctx.gpa.free(nominate);
    try net.sendDatagram(ctx.io, &agent_b, host, port_a, nominate);

    const nominate_at_a = try net.receiveDatagram(ctx.io, &agent_a, &buffer);
    var nominate_message = try stun.parse(ctx.gpa, nominate_at_a.data);
    defer nominate_message.deinit(ctx.gpa);
    const nominate_request = try ice.parseCheckRequest(&nominate_message);
    try ctx.stdout.print(
        "nominate: B sends USE-CANDIDATE {s}, A sees role {s}, conflict {s}\n",
        .{
            yesNo(nominate_request.use_candidate),
            @tagName(nominate_request.role orelse .controlled),
            @tagName(ice.resolveRoleConflict(.controlled, a_tiebreaker, nominate_request.role, nominate_request.tiebreaker)),
        },
    );

    const nominate_response = try ice.buildCheckResponse(
        ctx.gpa,
        nominate_message.transaction_id,
        toStunAddress(nominate_at_a.from),
        a_password,
    );
    defer ctx.gpa.free(nominate_response);
    try net.sendDatagram(ctx.io, &agent_a, host, port_b, nominate_response);

    const nominated = try net.receiveDatagram(ctx.io, &agent_b, &buffer);
    try ctx.stdout.print(
        "selected: nomination response MI {s}, FP {s}\n",
        .{
            yesNo(stun.verifyIntegrity(nominated.data, a_password)),
            yesNo(stun.verifyFingerprint(nominated.data)),
        },
    );

    // --- 4. Consent freshness --------------------------------------------
    try ctx.stdout.writeAll("\nconsent: interval 20 ms, expiry 100 ms\n");
    var consent = ice.Consent{};

    var round: usize = 0;
    while (round < 5) : (round += 1) {
        try time.sleepMilliseconds(ctx.io, consent_interval_ms);

        var tid_consent: [12]u8 = undefined;
        ctx.io.random(&tid_consent);
        const probe = try ice.buildCheckRequest(ctx.gpa, .{
            .transaction_id = tid_consent,
            .local_ufrag = b_ufrag,
            .remote_ufrag = a_ufrag,
            .local_priority = try ice.candidatePriority(.host, 65535, 1),
            .role = .controlling,
            .tiebreaker = b_tiebreaker,
            .remote_password = a_password,
        });
        defer ctx.gpa.free(probe);
        consent.markSent();
        try net.sendDatagram(ctx.io, &agent_b, host, port_a, probe);

        const probe_at_a = try net.receiveDatagram(ctx.io, &agent_a, &buffer);
        var probe_message = try stun.parse(ctx.gpa, probe_at_a.data);
        defer probe_message.deinit(ctx.gpa);

        const probe_response = try ice.buildCheckResponse(
            ctx.gpa,
            probe_message.transaction_id,
            toStunAddress(probe_at_a.from),
            a_password,
        );
        defer ctx.gpa.free(probe_response);
        try net.sendDatagram(ctx.io, &agent_a, host, port_b, probe_response);

        const reply = try net.receiveDatagram(ctx.io, &agent_b, &buffer);
        if (stun.verifyIntegrity(reply.data, a_password) and stun.verifyFingerprint(reply.data)) {
            consent.onResponse(monotonicNanoseconds(ctx.io));
        }

        try ctx.stdout.print(
            "  round {d}: fresh {s}, remaining {d} ms, sent {d}, ok {d}\n",
            .{
                round + 1,
                yesNo(consent.isFresh(monotonicNanoseconds(ctx.io), msToNs(consent_expiry_ms))),
                consent.remainingMs(monotonicNanoseconds(ctx.io), msToNs(consent_expiry_ms)) orelse -1,
                consent.checks_sent,
                consent.checks_succeeded,
            },
        );
    }

    // Stop responding and let consent lapse.
    consent.markSent();
    try time.sleepMilliseconds(ctx.io, consent_expiry_ms + 20);
    const now = monotonicNanoseconds(ctx.io);
    try ctx.stdout.print(
        "  silent: fresh {s}, remaining {d} ms after {d} ms without a reply\n",
        .{
            yesNo(consent.isFresh(now, msToNs(consent_expiry_ms))),
            consent.remainingMs(now, msToNs(consent_expiry_ms)) orelse -1,
            consent_expiry_ms + 20,
        },
    );

    // --- 5. Tampering -----------------------------------------------------
    const tamper_mi = try ctx.gpa.dupe(u8, first_check);
    defer ctx.gpa.free(tamper_mi);
    tamper_mi[24] ^= 0x01;
    const tamper_fp = try ctx.gpa.dupe(u8, first_check);
    defer ctx.gpa.free(tamper_fp);
    tamper_fp[tamper_fp.len - 1] ^= 0x01;
    try ctx.stdout.print(
        "\ntamper : MI byte -> integrity {s}, fingerprint {s}; FP byte -> integrity {s}, fingerprint {s}\n",
        .{
            yesNo(stun.verifyIntegrity(tamper_mi, b_password)),
            yesNo(stun.verifyFingerprint(tamper_mi)),
            yesNo(stun.verifyIntegrity(tamper_fp, b_password)),
            yesNo(stun.verifyFingerprint(tamper_fp)),
        },
    );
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

fn monotonicNanoseconds(io: std.Io) i64 {
    return @intCast(time.monotonic(io).raw.nanoseconds);
}

fn msToNs(milliseconds: i64) i64 {
    return milliseconds * std.time.ns_per_ms;
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Run two ICE agents over real UDP: role conflict with 487, nomination
        \\with USE-CANDIDATE, consent freshness and tamper rejection.
        \\
        \\Usage:
        \\  rtc-zig run ch07/21_ice_udp [options]
        \\
        \\Options:
        \\  --host <ip>   Bind address for both sockets (default 127.0.0.1)
        \\
    );
}

test "lesson role decision keeps the higher tiebreaker" {
    try std.testing.expectEqual(
        ice.RoleConflict.send_487,
        ice.resolveRoleConflict(.controlling, b_tiebreaker, .controlling, a_tiebreaker),
    );
    try std.testing.expectEqual(
        ice.RoleConflict.switch_role,
        ice.resolveRoleConflict(.controlling, a_tiebreaker, .controlling, b_tiebreaker),
    );
}
