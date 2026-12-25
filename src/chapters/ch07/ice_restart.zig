//! ICE restart (RFC 8445 section 9): rotate the credentials, flush the
//! checklist and consent, keep the roles.
//!
//! A restart is signalled by a change of *both* the username fragment and the
//! password. The old session state is dropped except for the roles, so the
//! controlling agent stays controlling and the tiebreaker is unchanged.
//!
//!   1. generation 0: fixed credentials, one UDP pair, succeeded + nominated;
//!   2. B rotates its ufrag and password (generation 1);
//!   3. A sees the new remote credentials and restarts too;
//!   4. a check built with the pre-restart credentials fails the USERNAME
//!      check and MESSAGE-INTEGRITY;
//!   5. the same candidates produce a fresh checklist, and the new check
//!      succeeds and is nominated again.
//!
//!   rtc-zig run ch07/24_ice_restart

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const stun = @import("../../rtc/stun.zig");
const ice = @import("../../rtc/ice.zig");

const a_ufrag = "aQ1x";
const a_password = "aPassword0123456789abc";
const b_ufrag = "bZ2y";
const b_password = "bPassword0123456789abc";

const a_tiebreaker: u64 = 0x1111_1111_1111_1111;
const b_tiebreaker: u64 = 0x2222_2222_2222_2222;

const consent_expiry_ns: i64 = 30 * std.time.ns_per_s;
const now_ns: i64 = 0;

pub fn run(ctx: Context) !void {
    if (args.flag(ctx.args, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    var agent_a = try ice.Session.init(ctx.io, .controlling, a_tiebreaker);
    var agent_b = try ice.Session.init(ctx.io, .controlled, b_tiebreaker);
    try agent_a.local.set(a_ufrag, a_password, 0);
    try agent_a.remote.set(b_ufrag, b_password, 0);
    try agent_b.local.set(b_ufrag, b_password, 0);
    try agent_b.remote.set(a_ufrag, a_password, 0);

    try ctx.stdout.print(
        "session : A controlling tb {x}, B controlled tb {x}\n",
        .{ agent_a.tiebreaker, agent_b.tiebreaker },
    );
    try ctx.stdout.print("gen 0   : A {s}/{d}-char pwd, B {s}/{d}-char pwd\n", .{
        agent_a.local.ufragText(),
        agent_a.local.password_len,
        agent_b.local.ufragText(),
        agent_b.local.password_len,
    });

    // The candidate set may stay identical across a restart; only the
    // credentials and the checklist state are new.
    var local = [_]ice.Candidate{try makeCandidate(gpa, ipv4(.{ 127, 0, 0, 1 }, 5000))};
    var remote = [_]ice.Candidate{try makeCandidate(gpa, ipv4(.{ 127, 0, 0, 1 }, 6000))};
    defer {
        for (&local) |*candidate| candidate.deinit(gpa);
        for (&remote) |*candidate| candidate.deinit(gpa);
    }

    var first_checklist = try ice.Checklist.init(gpa, &local, &remote, true);
    defer first_checklist.deinit(gpa);

    try ctx.stdout.writeAll("\nGeneration 0:\n");
    try runCheck(ctx, &first_checklist, &agent_a, &agent_b);
    agent_a.consent.markSent();
    agent_a.consent.onResponse(now_ns);
    try printConsent(ctx, "consent ", &agent_a.consent);

    // --- B restarts: both credentials change ------------------------------
    try agent_b.restart(ctx.io);
    try ctx.stdout.print("\nrestart : B rotates ufrag and password -> generation {d}\n", .{
        agent_b.local.generation,
    });

    const update_at_a = try agent_a.updateRemote(
        ctx.io,
        agent_b.local.ufragText(),
        agent_b.local.passwordText(),
    );
    try ctx.stdout.print("detect  : A sees new remote credentials -> {s}, generation {d}\n", .{
        @tagName(update_at_a),
        agent_a.local.generation,
    });

    const update_at_b = try agent_b.updateRemote(
        ctx.io,
        agent_a.local.ufragText(),
        agent_a.local.passwordText(),
    );
    try ctx.stdout.print("answer  : B stores A's new credentials -> {s}, generation {d}\n", .{
        @tagName(update_at_b),
        agent_b.local.generation,
    });

    // --- A pre-restart check is now stale ---------------------------------
    var stale_tid: [12]u8 = undefined;
    ctx.io.random(&stale_tid);
    const stale_request = try ice.buildCheckRequest(gpa, .{
        .transaction_id = stale_tid,
        .local_ufrag = a_ufrag,
        .remote_ufrag = b_ufrag,
        .local_priority = try ice.candidatePriority(.host, 65535, 1),
        .role = .controlling,
        .tiebreaker = a_tiebreaker,
        .remote_password = b_password,
    });
    defer gpa.free(stale_request);

    var stale_parsed = try stun.parse(gpa, stale_request);
    defer stale_parsed.deinit(gpa);
    const stale_check = try ice.parseCheckRequest(&stale_parsed);
    try ctx.stdout.print(
        "stale   : USERNAME {s} -> match {s}, MESSAGE-INTEGRITY {s}\n",
        .{
            stale_check.username,
            yesNo(ice.usernameMatches(
                stale_check.username,
                agent_b.local.ufragText(),
                agent_a.local.ufragText(),
            )),
            yesNo(stun.verifyIntegrity(stale_request, agent_b.local.passwordText())),
        },
    );

    try ctx.stdout.print("roles   : A {s}, B {s} (unchanged by the restart)\n", .{
        @tagName(agent_a.role),
        @tagName(agent_b.role),
    });
    try printConsent(ctx, "consent ", &agent_a.consent);

    // --- Same candidates, fresh checklist and credentials -----------------
    var second_checklist = try ice.Checklist.init(gpa, &local, &remote, true);
    defer second_checklist.deinit(gpa);

    try ctx.stdout.print("\nGeneration {d}:\n", .{agent_a.local.generation});
    try runCheck(ctx, &second_checklist, &agent_a, &agent_b);
    agent_a.consent.markSent();
    agent_a.consent.onResponse(now_ns);
    try printConsent(ctx, "consent ", &agent_a.consent);
}

/// Runs one connectivity check on the next pair and nominates it when both of
/// the receiver's checks pass.
fn runCheck(
    ctx: Context,
    checklist: *ice.Checklist,
    from: *const ice.Session,
    to: *const ice.Session,
) !void {
    const pair = checklist.next() orelse return error.NoPair;

    var transaction_id: [12]u8 = undefined;
    ctx.io.random(&transaction_id);
    const request = try ice.buildCheckRequest(ctx.gpa, .{
        .transaction_id = transaction_id,
        .local_ufrag = from.local.ufragText(),
        .remote_ufrag = to.local.ufragText(),
        .local_priority = pair.local.priority,
        .role = from.role,
        .tiebreaker = from.tiebreaker,
        .use_candidate = true,
        .remote_password = to.local.passwordText(),
    });
    defer ctx.gpa.free(request);

    var parsed = try stun.parse(ctx.gpa, request);
    defer parsed.deinit(ctx.gpa);
    const check = try ice.parseCheckRequest(&parsed);

    const username_ok = ice.usernameMatches(
        check.username,
        to.local.ufragText(),
        from.local.ufragText(),
    );
    const integrity_ok = stun.verifyIntegrity(request, to.local.passwordText());

    const response = try ice.buildCheckResponse(
        ctx.gpa,
        transaction_id,
        pair.local.address,
        to.local.passwordText(),
    );
    defer ctx.gpa.free(response);

    var response_parsed = try stun.parse(ctx.gpa, response);
    defer response_parsed.deinit(ctx.gpa);
    const mapped = try ice.parseCheckResponse(&response_parsed);

    try ctx.stdout.print(
        "check   : USERNAME {s}, MI {s}, XOR-MAPPED {d}.{d}.{d}.{d}:{d}, {d} B\n",
        .{
            check.username,
            yesNo(integrity_ok),
            mapped.address[0],
            mapped.address[1],
            mapped.address[2],
            mapped.address[3],
            mapped.port,
            request.len,
        },
    );

    if (!username_ok or !integrity_ok) return;
    checklist.markSucceeded(pair);
    checklist.nominate(pair);
    try ctx.stdout.print("          pair succeeded and nominated, waiting {d}, frozen {d}\n", .{
        checklist.countState(.waiting),
        checklist.countState(.frozen),
    });
}

fn printConsent(ctx: Context, label: []const u8, consent: *const ice.Consent) !void {
    const remaining = consent.remainingMs(now_ns, consent_expiry_ns);
    if (remaining) |milliseconds| {
        try ctx.stdout.print("{s}: fresh, remaining {d} ms\n", .{ label, milliseconds });
    } else {
        try ctx.stdout.print("{s}: reset, no response in this session yet\n", .{label});
    }
}

fn makeCandidate(gpa: std.mem.Allocator, address: stun.SocketAddress) !ice.Candidate {
    return .{
        .foundation = try ice.computeFoundation(gpa, .host, .udp, address, null),
        .component = 1,
        .transport = .udp,
        .priority = try ice.candidatePriority(.host, 65535, 1),
        .address = address,
        .kind = .host,
    };
}

fn ipv4(bytes: [4]u8, port: u16) stun.SocketAddress {
    var address: [16]u8 = @splat(0);
    @memcpy(address[0..4], &bytes);
    return .{ .family = .ipv4, .port = port, .address = address };
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Restart an ICE session: rotate ufrag and password, flush the checklist
        \\and consent, keep the roles, and reject checks with stale credentials.
        \\
        \\Usage:
        \\  rtc-zig run ch07/24_ice_restart
        \\
    );
}

test "lesson credentials are valid ice-chars" {
    try std.testing.expect(ice.isValidCredentials(a_ufrag, a_password));
    try std.testing.expect(ice.isValidCredentials(b_ufrag, b_password));
}
