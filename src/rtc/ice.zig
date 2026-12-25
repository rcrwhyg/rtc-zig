//! ICE candidates and checklists (RFC 8445).
//!
//! Implemented:
//!   - SDP `candidate:` parsing and serialization
//!   - type/local priorities, foundation computation, pair priority
//!   - checklist construction, base substitution, pruning, initial unfreeze
//!   - pair states, triggered unfreezing and nomination
//!   - STUN Binding checks with USERNAME, PRIORITY, ICE-CONTROLLING/CONTROLLED,
//!     USE-CANDIDATE, MESSAGE-INTEGRITY and FINGERPRINT;
//!   - role conflict resolution (RFC 8445 section 7.3.1.1) and the 487 reply;
//!   - consent freshness (RFC 7675), driven by the caller's clock;
//!   - ICE restart (RFC 8445 section 9) through `Session`; the peer-visible
//!     state is a new ufrag *and* password, a fresh checklist and no consent,
//!     while the role and tiebreaker are kept;
//!   - TCP candidates (RFC 6544): active/passive and so/so pairing, passive
//!     locals pruned from the checklist, and `tcptype` in SDP.
//!
//! Not implemented: TURN candidate gathering, the full ICE-lite state machine
//! and a resident event loop. `ch07/21_ice_udp` drives UDP checks,
//! `ch07/24_ice_restart` covers credential rotation, and `ch07/25_ice_tcp`
//! runs a check over real loopback TCP with RFC 4571 framing.

const std = @import("std");
const stun = @import("stun.zig");

pub const Error = stun.Error || error{
    InvalidCandidate,
    InvalidComponent,
    InvalidCredentials,
    NotReady,
};

pub const CandidateKind = enum {
    host,
    srflx,
    prflx,
    relay,

    pub fn text(self: CandidateKind) []const u8 {
        return switch (self) {
            .host => "host",
            .srflx => "srflx",
            .prflx => "prflx",
            .relay => "relay",
        };
    }

    pub fn parse(value: []const u8) ?CandidateKind {
        if (std.mem.eql(u8, value, "host")) return .host;
        if (std.mem.eql(u8, value, "srflx")) return .srflx;
        if (std.mem.eql(u8, value, "prflx")) return .prflx;
        if (std.mem.eql(u8, value, "relay")) return .relay;
        return null;
    }
};

pub const Transport = enum {
    udp,
    tcp,

    pub fn text(self: Transport) []const u8 {
        return switch (self) {
            .udp => "udp",
            .tcp => "tcp",
        };
    }

    pub fn parse(value: []const u8) ?Transport {
        if (std.mem.eql(u8, value, "udp")) return .udp;
        if (std.mem.eql(u8, value, "tcp")) return .tcp;
        return null;
    }
};

pub const TcpType = enum {
    active,
    passive,
    so,

    pub fn text(self: TcpType) []const u8 {
        return switch (self) {
            .active => "active",
            .passive => "passive",
            .so => "so",
        };
    }

    pub fn parse(value: []const u8) ?TcpType {
        if (std.mem.eql(u8, value, "active")) return .active;
        if (std.mem.eql(u8, value, "passive")) return .passive;
        if (std.mem.eql(u8, value, "so")) return .so;
        return null;
    }
};

pub const Candidate = struct {
    /// Owned string; RFC 8445 only requires equality semantics.
    foundation: []u8,
    component: u16,
    transport: Transport,
    priority: u32,
    address: stun.SocketAddress,
    kind: CandidateKind,
    /// `raddr`/`rport`: the base of a reflexive or relayed candidate.
    base_address: ?stun.SocketAddress = null,
    tcp_type: ?TcpType = null,

    pub fn deinit(self: *Candidate, gpa: std.mem.Allocator) void {
        gpa.free(self.foundation);
        self.* = undefined;
    }

    /// The address a check is actually sent from. Reflexive candidates are
    /// sent from their base, as RFC 8445 section 6.1.2.4 requires.
    pub fn effectiveLocal(self: *const Candidate) stun.SocketAddress {
        if ((self.kind == .srflx or self.kind == .prflx) and self.base_address != null) {
            return self.base_address.?;
        }
        return self.address;
    }
};

/// Parses `candidate:...` or `a=candidate:...`. Unknown key/value pairs
/// (generation, network-id, ufrag, ...) are accepted and ignored.
pub fn parseCandidate(gpa: std.mem.Allocator, text: []const u8) Error!Candidate {
    var input = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, input, "a=")) input = input[2..];
    if (std.mem.startsWith(u8, input, "candidate:")) input = input["candidate:".len..];

    var tokens = std.mem.tokenizeScalar(u8, input, ' ');

    const foundation_text = tokens.next() orelse return error.InvalidCandidate;
    const component_text = tokens.next() orelse return error.InvalidCandidate;
    const transport_text = tokens.next() orelse return error.InvalidCandidate;
    const priority_text = tokens.next() orelse return error.InvalidCandidate;
    const address_text = tokens.next() orelse return error.InvalidCandidate;
    const port_text = tokens.next() orelse return error.InvalidCandidate;
    const typ_keyword = tokens.next() orelse return error.InvalidCandidate;
    const kind_text = tokens.next() orelse return error.InvalidCandidate;
    if (!std.mem.eql(u8, typ_keyword, "typ")) return error.InvalidCandidate;

    const component = std.fmt.parseInt(u16, component_text, 10) catch return error.InvalidCandidate;
    if (component == 0 or component > 256) return error.InvalidCandidate;
    const transport = Transport.parse(transport_text) orelse return error.InvalidCandidate;
    const priority = std.fmt.parseInt(u32, priority_text, 10) catch return error.InvalidCandidate;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidCandidate;
    const kind = CandidateKind.parse(kind_text) orelse return error.InvalidCandidate;

    var candidate = blk: {
        const foundation = try gpa.dupe(u8, foundation_text);
        errdefer gpa.free(foundation);
        break :blk Candidate{
            .foundation = foundation,
            .component = component,
            .transport = transport,
            .priority = priority,
            .address = try parseAddressText(address_text, port),
            .kind = kind,
        };
    };
    errdefer gpa.free(candidate.foundation);

    while (tokens.next()) |key| {
        const value = tokens.next() orelse return error.InvalidCandidate;
        if (std.mem.eql(u8, key, "raddr")) {
            candidate.base_address = try parseAddressText(value, 0);
        } else if (std.mem.eql(u8, key, "rport")) {
            if (candidate.base_address) |*base| {
                base.port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidCandidate;
            }
        } else if (std.mem.eql(u8, key, "tcptype")) {
            candidate.tcp_type = TcpType.parse(value) orelse return error.InvalidCandidate;
        }
    }

    return candidate;
}

/// Writes the attribute value without the `a=` prefix.
pub fn writeCandidate(writer: *std.Io.Writer, candidate: Candidate) !void {
    try writer.print("candidate:{s} {d} {s} {d} ", .{
        candidate.foundation,
        candidate.component,
        candidate.transport.text(),
        candidate.priority,
    });
    try writeAddressText(writer, candidate.address);
    try writer.print(" {d} typ {s}", .{ candidate.address.port, candidate.kind.text() });

    if (candidate.base_address) |base| {
        try writer.writeAll(" raddr ");
        try writeAddressText(writer, base);
        try writer.print(" rport {d}", .{base.port});
    }
    if (candidate.tcp_type) |tcp_type| {
        try writer.print(" tcptype {s}", .{tcp_type.text()});
    }
}

pub fn toSdp(gpa: std.mem.Allocator, candidate: Candidate) Error![]u8 {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    writer.writeAll("a=") catch return error.TooLarge;
    writeCandidate(&writer, candidate) catch return error.TooLarge;
    return gpa.dupe(u8, writer.buffered());
}

fn parseAddressText(text: []const u8, port: u16) Error!stun.SocketAddress {
    const parsed = std.Io.net.IpAddress.parse(text, port) catch return error.InvalidCandidate;
    return switch (parsed) {
        .ip4 => |ip4| blk: {
            var address: [16]u8 = @splat(0);
            @memcpy(address[0..4], &ip4.bytes);
            break :blk .{ .family = .ipv4, .port = port, .address = address };
        },
        .ip6 => |ip6| .{ .family = .ipv6, .port = port, .address = ip6.bytes },
    };
}

fn writeAddressText(writer: *std.Io.Writer, address: stun.SocketAddress) !void {
    if (address.family == .ipv4) {
        try writer.print("{d}.{d}.{d}.{d}", .{
            address.address[0],
            address.address[1],
            address.address[2],
            address.address[3],
        });
        return;
    }

    const ip6 = std.Io.net.Ip6Address{ .port = 0, .bytes = address.address };
    const ip = std.Io.net.IpAddress{ .ip6 = ip6 };
    var buffer: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{ip});
    // `{f}` renders IPv6 as "[addr]:port"; SDP wants the bare address.
    const end = std.mem.findScalar(u8, text, ']') orelse return error.InvalidCandidate;
    try writer.writeAll(text[1..end]);
}

// ---------------------------------------------------------------------------
// Priorities and foundations
// ---------------------------------------------------------------------------

pub const type_preference = struct {
    pub const host: u8 = 126;
    pub const prflx: u8 = 110;
    pub const srflx: u8 = 100;
    pub const relay: u8 = 0;
};

pub fn typePreference(kind: CandidateKind) u8 {
    return switch (kind) {
        .host => type_preference.host,
        .prflx => type_preference.prflx,
        .srflx => type_preference.srflx,
        .relay => type_preference.relay,
    };
}

/// RFC 8445 section 5.1.2.1: (2^24)*type + (2^8)*local + (256 - component).
pub fn candidatePriority(kind: CandidateKind, local_preference: u16, component: u16) error{InvalidComponent}!u32 {
    if (component < 1 or component > 256) return error.InvalidComponent;
    return (@as(u32, typePreference(kind)) << 24) |
        (@as(u32, local_preference) << 8) |
        (256 - @as(u32, component));
}

/// Foundation: candidates share it when the type, base IP, transport and (for
/// reflexive/relayed candidates) the server IP are equal. Ports are ignored.
/// The result is a short hash; RFC 8445 treats the value as opaque.
pub fn computeFoundation(
    gpa: std.mem.Allocator,
    kind: CandidateKind,
    transport: Transport,
    base: stun.SocketAddress,
    server: ?stun.SocketAddress,
) Error![]u8 {
    var buffer: [40]u8 = undefined;
    var length: usize = 0;

    buffer[length] = switch (kind) {
        .host => 'h',
        .srflx => 's',
        .prflx => 'p',
        .relay => 'r',
    };
    length += 1;
    buffer[length] = switch (transport) {
        .udp => 'u',
        .tcp => 't',
    };
    length += 1;

    const base_length: usize = if (base.family == .ipv4) 4 else 16;
    @memcpy(buffer[length..][0..base_length], base.address[0..base_length]);
    length += base_length;

    if (server) |server_address| {
        const server_length: usize = if (server_address.family == .ipv4) 4 else 16;
        @memcpy(buffer[length..][0..server_length], server_address.address[0..server_length]);
        length += server_length;
    }

    const hash = std.hash.Fnv1a_32.hash(buffer[0..length]);
    return std.fmt.allocPrint(gpa, "{x:0>8}", .{hash});
}

/// RFC 8445 section 6.1.2.3. G is the controlling agent's candidate priority
/// and D is the controlled agent's.
pub fn pairPriority(controlling: u32, controlled: u32) u64 {
    const low = @min(controlling, controlled);
    const high = @max(controlling, controlled);
    return (@as(u64, low) << 32) + (@as(u64, high) << 1) + (if (controlling > controlled) @as(u64, 1) else 0);
}

// ---------------------------------------------------------------------------
// TCP pairing (RFC 6544)
// ---------------------------------------------------------------------------

pub const Pairing = enum {
    ok,
    component_mismatch,
    transport_mismatch,
    tcp_type_missing,
    tcp_direction_mismatch,
};

/// RFC 6544 section 6.2: only these TCP combinations may be paired. Note that
/// active/active, passive/passive, active/so and passive/so are all illegal.
pub fn tcpPairingAllowed(local: TcpType, remote: TcpType) bool {
    return switch (local) {
        .active => remote == .passive,
        .passive => remote == .active,
        .so => remote == .so,
    };
}

/// Checks whether two candidates may form a pair. `tcptype` is mandatory on
/// TCP candidates (RFC 6544 section 4.5), so a TCP candidate without it is
/// unusable rather than silently treated as UDP-like.
pub fn pairingStatus(local: *const Candidate, remote: *const Candidate) Pairing {
    if (local.component != remote.component) return .component_mismatch;
    if (local.transport != remote.transport) return .transport_mismatch;
    if (local.transport == .tcp) {
        const local_type = local.tcp_type orelse return .tcp_type_missing;
        const remote_type = remote.tcp_type orelse return .tcp_type_missing;
        if (!tcpPairingAllowed(local_type, remote_type)) return .tcp_direction_mismatch;
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Checklist
// ---------------------------------------------------------------------------

pub const PairState = enum {
    frozen,
    waiting,
    in_progress,
    succeeded,
    failed,
};

pub const Pair = struct {
    local: *const Candidate,
    remote: *const Candidate,
    priority: u64,
    state: PairState = .frozen,
    nominated: bool = false,
    valid: bool = false,
};

pub const Checklist = struct {
    pairs: []Pair,

    /// Builds pairs for matching component and transport, orders them by
    /// descending pair priority, prunes redundant pairs, then unfreezes one
    /// pair per foundation (lowest component, then highest priority).
    ///
    /// The pairs borrow both candidate slices: they must outlive the checklist
    /// and must not be moved.
    pub fn init(
        gpa: std.mem.Allocator,
        local: []const Candidate,
        remote: []const Candidate,
        local_is_controlling: bool,
    ) Error!Checklist {
        var list: std.ArrayList(Pair) = .empty;
        errdefer list.deinit(gpa);

        for (local) |*local_candidate| {
            for (remote) |*remote_candidate| {
                if (pairingStatus(local_candidate, remote_candidate) != .ok) continue;

                const controlling = if (local_is_controlling) local_candidate.priority else remote_candidate.priority;
                const controlled = if (local_is_controlling) remote_candidate.priority else local_candidate.priority;
                try list.append(gpa, .{
                    .local = local_candidate,
                    .remote = remote_candidate,
                    .priority = pairPriority(controlling, controlled),
                });
            }
        }

        std.sort.pdq(Pair, list.items, {}, lessPair);

        // RFC 8445 section 6.1.2.4: drop a pair when a higher-priority pair has
        // the same base for the local candidate and an identical remote one.
        var kept: usize = 0;
        for (list.items) |candidate_pair| {
            var redundant = false;
            for (list.items[0..kept]) |existing| {
                if (sameTarget(existing, candidate_pair)) {
                    redundant = true;
                    break;
                }
            }
            if (!redundant) {
                list.items[kept] = candidate_pair;
                kept += 1;
            }
        }
        list.shrinkRetainingCapacity(kept);

        // RFC 6544 section 6.2: the agent that owns a passive TCP candidate
        // never sends checks on it (only answers them), so those pairs are
        // removed from its checklist. Only the active side runs the check.
        var kept_tcp: usize = 0;
        for (list.items) |candidate_pair| {
            if (candidate_pair.local.transport == .tcp and
                candidate_pair.local.tcp_type == .passive) continue;
            list.items[kept_tcp] = candidate_pair;
            kept_tcp += 1;
        }
        list.shrinkRetainingCapacity(kept_tcp);

        var checklist = Checklist{ .pairs = try list.toOwnedSlice(gpa) };
        checklist.unfreezeInitial();
        return checklist;
    }

    pub fn deinit(self: *Checklist, gpa: std.mem.Allocator) void {
        gpa.free(self.pairs);
        self.* = undefined;
    }

    fn unfreezeInitial(self: *Checklist) void {
        for (self.pairs) |*candidate_pair| {
            var first = true;
            for (self.pairs) |*other| {
                if (other == candidate_pair) continue;
                if (!sameFoundation(other.*, candidate_pair.*)) continue;
                if (betterInitial(other.*, candidate_pair.*)) {
                    first = false;
                    break;
                }
            }
            if (first) candidate_pair.state = .waiting;
        }
    }

    /// Returns the highest-priority waiting pair and moves it to in_progress.
    pub fn next(self: *Checklist) ?*Pair {
        for (self.pairs) |*candidate_pair| {
            if (candidate_pair.state == .waiting) {
                candidate_pair.state = .in_progress;
                return candidate_pair;
            }
        }
        return null;
    }

    /// A successful check also unfreezes pairs with the same pair foundation.
    pub fn markSucceeded(self: *Checklist, target: *Pair) void {
        target.state = .succeeded;
        target.valid = true;
        for (self.pairs) |*other| {
            if (other.state == .frozen and sameFoundation(other.*, target.*)) other.state = .waiting;
        }
    }

    pub fn markFailed(self: *Checklist, target: *Pair) void {
        _ = self;
        target.state = .failed;
    }

    pub fn nominate(self: *Checklist, target: *Pair) void {
        _ = self;
        target.nominated = true;
    }

    /// The pair both agents can use: valid and nominated.
    pub fn selected(self: *const Checklist) ?*Pair {
        for (self.pairs) |*candidate_pair| {
            if (candidate_pair.valid and candidate_pair.nominated) return candidate_pair;
        }
        return null;
    }

    pub fn firstValid(self: *const Checklist) ?*Pair {
        for (self.pairs) |*candidate_pair| {
            if (candidate_pair.valid) return candidate_pair;
        }
        return null;
    }

    pub fn countState(self: *const Checklist, state: PairState) usize {
        var count: usize = 0;
        for (self.pairs) |candidate_pair| {
            if (candidate_pair.state == state) count += 1;
        }
        return count;
    }
};

fn lessPair(_: void, a: Pair, b: Pair) bool {
    if (a.priority != b.priority) return a.priority > b.priority;
    if (a.local.component != b.local.component) return a.local.component < b.local.component;
    return false;
}

fn sameTarget(a: Pair, b: Pair) bool {
    const a_local = a.local.effectiveLocal();
    const b_local = b.local.effectiveLocal();
    if (!std.mem.eql(u8, &a_local.address, &b_local.address)) return false;
    if (a_local.port != b_local.port) return false;
    if (a.remote.address.port != b.remote.address.port) return false;
    if (a.remote.component != b.remote.component) return false;
    return std.mem.eql(u8, &a.remote.address.address, &b.remote.address.address);
}

fn sameFoundation(a: Pair, b: Pair) bool {
    return std.mem.eql(u8, a.local.foundation, b.local.foundation) and
        std.mem.eql(u8, a.remote.foundation, b.remote.foundation);
}

fn betterInitial(a: Pair, b: Pair) bool {
    const a_component = a.local.component;
    const b_component = b.local.component;
    if (a_component != b_component) return a_component < b_component;
    return a.priority > b.priority;
}

// ---------------------------------------------------------------------------
// Connectivity checks
// ---------------------------------------------------------------------------

pub const Role = enum { controlling, controlled };

pub const CheckRequestInput = struct {
    transaction_id: [12]u8,
    local_ufrag: []const u8,
    remote_ufrag: []const u8,
    local_priority: u32,
    role: Role,
    tiebreaker: u64,
    use_candidate: bool = false,
    /// Remote peer's password (short-term) or long-term key.
    remote_password: []const u8,
};

pub fn buildCheckRequest(gpa: std.mem.Allocator, input: CheckRequestInput) Error![]u8 {
    var username_buffer: [520]u8 = undefined;
    const username = std.fmt.bufPrint(&username_buffer, "{s}:{s}", .{
        input.remote_ufrag,
        input.local_ufrag,
    }) catch return error.TooLarge;

    var priority_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &priority_bytes, input.local_priority, .big);
    var tiebreaker_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &tiebreaker_bytes, input.tiebreaker, .big);

    var attributes: [4]stun.AttributeInput = undefined;
    attributes[0] = .{ .kind = stun.attribute_kind.username, .value = username };
    attributes[1] = .{ .kind = stun.attribute_kind.priority, .value = &priority_bytes };
    attributes[2] = .{
        .kind = switch (input.role) {
            .controlling => stun.attribute_kind.ice_controlling,
            .controlled => stun.attribute_kind.ice_controlled,
        },
        .value = &tiebreaker_bytes,
    };
    var count: usize = 3;
    if (input.use_candidate) {
        attributes[3] = .{ .kind = stun.attribute_kind.use_candidate, .value = &[_]u8{} };
        count = 4;
    }

    return stun.buildWithOptions(gpa, stun.method.binding, .request, input.transaction_id, attributes[0..count], .{
        .integrity_key = input.remote_password,
        .fingerprint = true,
    });
}

pub const ParsedCheckRequest = struct {
    username: []const u8,
    priority: u32,
    use_candidate: bool,
    role: ?Role,
    tiebreaker: ?u64,
};

pub fn parseCheckRequest(message: *const stun.Message) Error!ParsedCheckRequest {
    if (message.method != stun.method.binding or message.class != .request) return error.InvalidAttribute;

    const username = message.attribute(stun.attribute_kind.username) orelse return error.InvalidAttribute;
    const priority_value = message.attribute(stun.attribute_kind.priority) orelse return error.InvalidAttribute;
    if (priority_value.len != 4) return error.InvalidAttribute;

    var role: ?Role = null;
    var tiebreaker: ?u64 = null;
    if (message.attribute(stun.attribute_kind.ice_controlling)) |value| {
        if (value.len != 8) return error.InvalidAttribute;
        role = .controlling;
        tiebreaker = std.mem.readInt(u64, value[0..8], .big);
    } else if (message.attribute(stun.attribute_kind.ice_controlled)) |value| {
        if (value.len != 8) return error.InvalidAttribute;
        role = .controlled;
        tiebreaker = std.mem.readInt(u64, value[0..8], .big);
    }

    return .{
        .username = username,
        .priority = std.mem.readInt(u32, priority_value[0..4], .big),
        .use_candidate = message.attribute(stun.attribute_kind.use_candidate) != null,
        .role = role,
        .tiebreaker = tiebreaker,
    };
}

/// A Binding request carries USERNAME = `remote_ufrag:local_ufrag` from the
/// sender's point of view. The receiver therefore compares the first half with
/// its own local ufrag and the second half with the sender's. A check that
/// still carries pre-restart credentials must be discarded (RFC 8445 sections
/// 7.3 and 9).
pub fn usernameMatches(username: []const u8, local_ufrag: []const u8, remote_ufrag: []const u8) bool {
    const colon = std.mem.findScalar(u8, username, ':') orelse return false;
    return std.mem.eql(u8, username[0..colon], local_ufrag) and
        std.mem.eql(u8, username[colon + 1 ..], remote_ufrag);
}

pub fn buildCheckResponse(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    mapped: stun.SocketAddress,
    local_password: []const u8,
) Error![]u8 {
    var value_buffer: [20]u8 = undefined;
    const value = stun.writeAddressValue(mapped, transaction_id, true, &value_buffer);
    const attributes = [_]stun.AttributeInput{
        .{ .kind = stun.attribute_kind.xor_mapped_address, .value = value },
    };
    return stun.buildWithOptions(gpa, stun.method.binding, .success_response, transaction_id, &attributes, .{
        .integrity_key = local_password,
        .fingerprint = true,
    });
}

pub fn parseCheckResponse(message: *const stun.Message) Error!stun.SocketAddress {
    if (message.method != stun.method.binding or message.class != .success_response) {
        return error.InvalidAttribute;
    }
    const value = message.attribute(stun.attribute_kind.xor_mapped_address) orelse return error.InvalidAttribute;
    return stun.parseAddress(value, message.transaction_id, true);
}

/// Outcome of comparing an incoming check with our own role (RFC 8445
/// section 7.3.1.1). The agent with the lower tiebreaker gives way; the one
/// with the higher tiebreaker answers 487 and expects a retry.
pub const RoleConflict = enum {
    none,
    /// Switch our role and retry the check.
    switch_role,
    /// We win: answer 487 Role Conflict.
    send_487,
};

pub fn resolveRoleConflict(
    local_role: Role,
    local_tiebreaker: u64,
    remote_role: ?Role,
    remote_tiebreaker: ?u64,
) RoleConflict {
    const remote = remote_role orelse return .none;
    const remote_tb = remote_tiebreaker orelse return .none;
    if (local_role != remote) return .none;

    return switch (local_role) {
        .controlling => if (local_tiebreaker >= remote_tb) .send_487 else .switch_role,
        .controlled => if (local_tiebreaker >= remote_tb) .switch_role else .send_487,
    };
}

/// Builds a 487 Role Conflict error response. ERROR-CODE carries the class in
/// bits 8..10 and the number in bits 0..7.
pub fn buildRoleConflictResponse(
    gpa: std.mem.Allocator,
    transaction_id: [12]u8,
    local_password: []const u8,
) Error![]u8 {
    var value: [4]u8 = undefined;
    std.mem.writeInt(u32, &value, (@as(u32, 4) << 8) | 87, .big);
    const attributes = [_]stun.AttributeInput{
        .{ .kind = stun.attribute_kind.error_code, .value = &value },
    };
    return stun.buildWithOptions(gpa, stun.method.binding, .error_response, transaction_id, &attributes, .{
        .integrity_key = local_password,
        .fingerprint = true,
    });
}

/// Consent freshness for a selected pair (RFC 7675). A check is sent every
/// `interval_ns`; consent expires if no response arrives for `expiry_ns`.
pub const Consent = struct {
    pub const default_interval_ns: i64 = 5 * std.time.ns_per_s;
    pub const default_expiry_ns: i64 = 30 * std.time.ns_per_s;

    last_success_ns: ?i64 = null,
    checks_sent: usize = 0,
    checks_succeeded: usize = 0,

    pub fn markSent(self: *Consent) void {
        self.checks_sent += 1;
    }

    pub fn onResponse(self: *Consent, now_ns: i64) void {
        self.last_success_ns = now_ns;
        self.checks_succeeded += 1;
    }

    /// True when a new Binding request is due (or no response has ever been
    /// seen and the caller wants to probe immediately).
    pub fn needsRequest(self: *const Consent, now_ns: i64, interval_ns: i64) bool {
        const last = self.last_success_ns orelse return true;
        return now_ns - last >= interval_ns;
    }

    pub fn isFresh(self: *const Consent, now_ns: i64, expiry_ns: i64) bool {
        const last = self.last_success_ns orelse return false;
        return now_ns - last <= expiry_ns;
    }

    /// Milliseconds left before consent expires; null when it never started.
    pub fn remainingMs(self: *const Consent, now_ns: i64, expiry_ns: i64) ?i64 {
        const last = self.last_success_ns orelse return null;
        return @divTrunc(expiry_ns - (now_ns - last), std.time.ns_per_ms);
    }
};

// ---------------------------------------------------------------------------
// Credentials and ICE restart (RFC 8445 section 9)
// ---------------------------------------------------------------------------

pub const max_credential_length: usize = 256;
pub const min_ufrag_length: usize = 4;
pub const min_password_length: usize = 22;

/// RFC 8445 section 5.3: ufrag and password are built from ice-char, which is
/// ALPHA / DIGIT / "+" / "/". That is exactly the standard base64 alphabet.
pub fn isIceCharacter(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '/';
}

pub fn isValidCredentials(ufrag: []const u8, password: []const u8) bool {
    if (ufrag.len < min_ufrag_length or ufrag.len > max_credential_length) return false;
    if (password.len < min_password_length or password.len > max_credential_length) return false;
    for (ufrag) |byte| {
        if (!isIceCharacter(byte)) return false;
    }
    for (password) |byte| {
        if (!isIceCharacter(byte)) return false;
    }
    return true;
}

/// One side's ufrag/password pair. Fixed-size storage keeps the session
/// value-copyable and free of allocator lifetimes; 512 bytes is small enough
/// that the copy is cheaper than ownership bookkeeping.
pub const Credentials = struct {
    ufrag: [max_credential_length]u8 = @splat(0),
    ufrag_len: usize = 0,
    password: [max_credential_length]u8 = @splat(0),
    password_len: usize = 0,
    /// Session generation, bumped by every restart.
    generation: u32 = 0,

    pub fn ufragText(self: *const Credentials) []const u8 {
        return self.ufrag[0..self.ufrag_len];
    }

    pub fn passwordText(self: *const Credentials) []const u8 {
        return self.password[0..self.password_len];
    }

    pub fn isEmpty(self: *const Credentials) bool {
        return self.ufrag_len == 0;
    }

    pub fn matches(self: *const Credentials, ufrag: []const u8, password: []const u8) bool {
        return std.mem.eql(u8, self.ufragText(), ufrag) and
            std.mem.eql(u8, self.passwordText(), password);
    }

    pub fn set(self: *Credentials, ufrag: []const u8, password: []const u8, generation: u32) Error!void {
        if (!isValidCredentials(ufrag, password)) return error.InvalidCredentials;
        @memcpy(self.ufrag[0..ufrag.len], ufrag);
        self.ufrag_len = ufrag.len;
        @memcpy(self.password[0..password.len], password);
        self.password_len = password.len;
        self.generation = generation;
    }

    /// 6 random bytes give an 8-character ufrag and 18 bytes give a
    /// 24-character password: both inside the RFC 8445 section 5.3 limits.
    pub fn generate(self: *Credentials, io: std.Io, generation: u32) std.Io.RandomSecureError!void {
        var ufrag_bytes: [6]u8 = undefined;
        var password_bytes: [18]u8 = undefined;
        try io.randomSecure(ufrag_bytes[0..]);
        try io.randomSecure(password_bytes[0..]);
        self.ufrag_len = std.base64.standard_no_pad.Encoder.encode(self.ufrag[0..], ufrag_bytes[0..]).len;
        self.password_len = std.base64.standard_no_pad.Encoder.encode(self.password[0..], password_bytes[0..]).len;
        self.generation = generation;
    }
};

pub const RemoteUpdate = enum {
    /// First credentials for this session; no restart happened.
    initial,
    /// Same ufrag and password; nothing to do.
    unchanged,
    /// New credentials; the session restarted.
    restarted,
};

/// Everything an ICE restart flushes, plus the role that it must keep
/// (RFC 8445 section 9: previous state is dropped *except* the roles).
pub const Session = struct {
    local: Credentials = .{},
    remote: Credentials = .{},
    role: Role = .controlling,
    tiebreaker: u64 = 0,
    consent: Consent = .{},
    /// Set by a locally initiated restart until the peer's new credentials
    /// arrive, so the answer does not bump the generation a second time.
    awaiting_remote: bool = false,

    pub fn init(io: std.Io, role: Role, tiebreaker: u64) std.Io.RandomSecureError!Session {
        var session = Session{ .role = role, .tiebreaker = tiebreaker };
        try session.local.generate(io, 0);
        return session;
    }

    /// Local restart: both the ufrag and the password must change, while the
    /// role and tiebreaker stay put. Consent and the checklist belong to the
    /// old session; the caller rebuilds the checklist from the new candidates.
    pub fn restart(self: *Session, io: std.Io) std.Io.RandomSecureError!void {
        try self.local.generate(io, self.local.generation + 1);
        self.consent = .{};
        self.awaiting_remote = true;
    }

    /// Applies credentials learned from SDP. New remote credentials always
    /// mean a restart; when the peer initiated it the local credentials are
    /// rotated here as well, which is why both sides end on the same
    /// generation.
    pub fn updateRemote(
        self: *Session,
        io: std.Io,
        ufrag: []const u8,
        password: []const u8,
    ) (Error || std.Io.RandomSecureError)!RemoteUpdate {
        if (!isValidCredentials(ufrag, password)) return error.InvalidCredentials;
        if (self.remote.matches(ufrag, password)) return .unchanged;

        if (self.remote.isEmpty()) {
            try self.remote.set(ufrag, password, 0);
            self.awaiting_remote = false;
            return .initial;
        }

        try self.remote.set(ufrag, password, self.remote.generation + 1);
        if (self.awaiting_remote) {
            self.awaiting_remote = false;
        } else {
            try self.restart(io);
            // The peer's credentials are already the new ones; `restart` only
            // touches local state, but clear the flag it just set.
            self.awaiting_remote = false;
        }
        return .restarted;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn ipv4(bytes: [4]u8, port: u16) stun.SocketAddress {
    var address: [16]u8 = @splat(0);
    @memcpy(address[0..4], &bytes);
    return .{ .family = .ipv4, .port = port, .address = address };
}

fn testCandidate(
    gpa: std.mem.Allocator,
    foundation: []const u8,
    component: u16,
    transport: Transport,
    priority: u32,
    address: stun.SocketAddress,
    kind: CandidateKind,
) !Candidate {
    return .{
        .foundation = try gpa.dupe(u8, foundation),
        .component = component,
        .transport = transport,
        .priority = priority,
        .address = address,
        .kind = kind,
    };
}

test "candidate attributes round trip" {
    const gpa = std.testing.allocator;
    const lines = [_][]const u8{
        "candidate:1 1 udp 2130706431 192.0.2.10 5000 typ host",
        "a=candidate:2 1 udp 1694498815 203.0.113.7 6000 typ srflx raddr 192.0.2.10 rport 5000",
        "candidate:3 1 udp 41885439 198.51.100.9 49152 typ relay raddr 203.0.113.7 rport 6000",
        "candidate:4 1 tcp 1518280447 192.0.2.10 9 typ host tcptype active",
        "candidate:5 2 udp 2130706430 2001:db8::10 5002 typ host",
        "candidate:6 1 udp 2130706431 192.0.2.10 5000 typ host generation 0 network-id 1",
    };

    for (lines) |line| {
        var candidate = try parseCandidate(gpa, line);
        defer candidate.deinit(gpa);

        const sdp = try toSdp(gpa, candidate);
        defer gpa.free(sdp);

        var reparsed = try parseCandidate(gpa, sdp);
        defer reparsed.deinit(gpa);

        try std.testing.expectEqual(candidate.component, reparsed.component);
        try std.testing.expectEqual(candidate.transport, reparsed.transport);
        try std.testing.expectEqual(candidate.priority, reparsed.priority);
        try std.testing.expectEqual(candidate.kind, reparsed.kind);
        try std.testing.expectEqual(candidate.address, reparsed.address);
        try std.testing.expectEqual(candidate.tcp_type, reparsed.tcp_type);
        if (candidate.base_address) |base| {
            try std.testing.expectEqual(base, reparsed.base_address.?);
        }
    }
}

test "invalid candidates are rejected" {
    const gpa = std.testing.allocator;
    const bad = [_][]const u8{
        "",
        "candidate:1 1 udp 100 192.0.2.1 5000",
        "candidate:1 0 udp 100 192.0.2.1 5000 typ host",
        "candidate:1 1 sctp 100 192.0.2.1 5000 typ host",
        "candidate:1 1 udp 100 999.0.2.1 5000 typ host",
        "candidate:1 1 udp 100 192.0.2.1 5000 kind host",
        "candidate:1 1 udp 100 192.0.2.1 5000 typ nope",
    };
    for (bad) |line| {
        try std.testing.expectError(error.InvalidCandidate, parseCandidate(gpa, line));
    }
}

test "candidate priority follows RFC 8445" {
    try std.testing.expectEqual(@as(u32, 0x7EFF_FFFF), try candidatePriority(.host, 65535, 1));
    try std.testing.expectEqual(@as(u32, 0x64FF_FFFE), try candidatePriority(.srflx, 65535, 2));
    try std.testing.expectEqual(@as(u32, 0x0000_00FF), try candidatePriority(.relay, 0, 1));
    try std.testing.expectError(error.InvalidComponent, candidatePriority(.host, 65535, 0));
    try std.testing.expectError(error.InvalidComponent, candidatePriority(.host, 65535, 257));
}

test "foundations group by type, base IP and transport" {
    const gpa = std.testing.allocator;
    const base = ipv4(.{ 192, 0, 2, 10 }, 5000);
    const other = ipv4(.{ 192, 0, 2, 11 }, 5000);
    const server = ipv4(.{ 203, 0, 113, 7 }, 3478);

    const a = try computeFoundation(gpa, .srflx, .udp, base, server);
    defer gpa.free(a);
    const b = try computeFoundation(gpa, .srflx, .udp, base, server);
    defer gpa.free(b);
    const different_type = try computeFoundation(gpa, .host, .udp, base, null);
    defer gpa.free(different_type);
    const different_base = try computeFoundation(gpa, .srflx, .udp, other, server);
    defer gpa.free(different_base);
    const different_server = try computeFoundation(gpa, .srflx, .udp, base, null);
    defer gpa.free(different_server);
    const different_transport = try computeFoundation(gpa, .srflx, .tcp, base, server);
    defer gpa.free(different_transport);

    try std.testing.expectEqualStrings(a, b);
    try std.testing.expectEqual(@as(usize, 8), a.len);
    try std.testing.expect(!std.mem.eql(u8, a, different_type));
    try std.testing.expect(!std.mem.eql(u8, a, different_base));
    try std.testing.expect(!std.mem.eql(u8, a, different_server));
    try std.testing.expect(!std.mem.eql(u8, a, different_transport));
}

test "pair priority follows the formula" {
    try std.testing.expectEqual(@as(u64, 429496729800), pairPriority(100, 100));
    try std.testing.expectEqual(@as(u64, 429496730001), pairPriority(200, 100));
    try std.testing.expectEqual(@as(u64, 429496730000), pairPriority(100, 200));
}

test "checklist orders, prunes and unfreezes one pair per foundation" {
    const gpa = std.testing.allocator;

    var local = [_]Candidate{
        try testCandidate(gpa, "lh", 1, .udp, 2130706431, ipv4(.{ 192, 0, 2, 10 }, 5000), .host),
        try testCandidate(gpa, "ls", 1, .udp, 1694498815, ipv4(.{ 203, 0, 113, 7 }, 6000), .srflx),
        try testCandidate(gpa, "lh", 2, .udp, 2130706430, ipv4(.{ 192, 0, 2, 10 }, 5000), .host),
    };
    local[1].base_address = ipv4(.{ 192, 0, 2, 10 }, 5000);
    defer {
        for (&local) |*candidate| candidate.deinit(gpa);
    }

    var remote = [_]Candidate{
        try testCandidate(gpa, "rh", 1, .udp, 2130706431, ipv4(.{ 198, 51, 100, 20 }, 6000), .host),
        try testCandidate(gpa, "rh", 2, .udp, 2130706430, ipv4(.{ 198, 51, 100, 20 }, 6000), .host),
    };
    defer {
        for (&remote) |*candidate| candidate.deinit(gpa);
    }

    var checklist = try Checklist.init(gpa, &local, &remote, true);
    defer checklist.deinit(gpa);

    // The srflx pair is pruned because its base equals the host candidate's
    // base and the remote candidate is the same.
    try std.testing.expectEqual(@as(usize, 2), checklist.pairs.len);
    try std.testing.expect(checklist.pairs[0].priority > checklist.pairs[1].priority);

    // Both pairs share one pair foundation; only the lowest component starts
    // waiting, the other stays frozen until the first check succeeds.
    try std.testing.expectEqual(@as(usize, 1), checklist.countState(.waiting));
    try std.testing.expectEqual(@as(usize, 1), checklist.countState(.frozen));

    const first = checklist.next().?;
    try std.testing.expectEqual(PairState.in_progress, first.state);
    try std.testing.expectEqual(@as(u16, 1), first.local.component);

    checklist.markSucceeded(first);
    try std.testing.expectEqual(@as(usize, 0), checklist.countState(.frozen));
    try std.testing.expectEqual(@as(usize, 1), checklist.countState(.waiting));

    checklist.nominate(first);
    try std.testing.expect(checklist.selected() == first);
}

test "connectivity checks carry credentials and integrity" {
    const gpa = std.testing.allocator;
    const transaction = [12]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };

    const request = try buildCheckRequest(gpa, .{
        .transaction_id = transaction,
        .local_ufrag = "Lq1",
        .remote_ufrag = "Rm2",
        .local_priority = 2130706431,
        .role = .controlling,
        .tiebreaker = 0x0102_0304_0506_0708,
        .use_candidate = true,
        .remote_password = "remote-pass",
    });
    defer gpa.free(request);

    try std.testing.expect(stun.verifyIntegrity(request, "remote-pass"));
    try std.testing.expect(!stun.verifyIntegrity(request, "other-pass"));
    try std.testing.expect(stun.verifyFingerprint(request));

    var parsed = try stun.parse(gpa, request);
    defer parsed.deinit(gpa);
    const check = try parseCheckRequest(&parsed);
    try std.testing.expectEqualStrings("Rm2:Lq1", check.username);
    try std.testing.expectEqual(@as(u32, 2130706431), check.priority);
    try std.testing.expect(check.use_candidate);
    try std.testing.expectEqual(Role.controlling, check.role.?);
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), check.tiebreaker.?);

    const mapped = ipv4(.{ 203, 0, 113, 7 }, 54321);
    const response = try buildCheckResponse(gpa, transaction, mapped, "local-pass");
    defer gpa.free(response);

    try std.testing.expect(stun.verifyIntegrity(response, "local-pass"));
    var parsed_response = try stun.parse(gpa, response);
    defer parsed_response.deinit(gpa);
    const decoded = try parseCheckResponse(&parsed_response);
    try std.testing.expectEqual(mapped, decoded);
}

test "role conflict follows the tiebreaker" {
    const controlling: Role = .controlling;
    const controlled: Role = .controlled;

    // Same controlling role: the lower tiebreaker switches, the higher answers 487.
    try std.testing.expectEqual(RoleConflict.send_487, resolveRoleConflict(controlling, 10, controlling, 5));
    try std.testing.expectEqual(RoleConflict.switch_role, resolveRoleConflict(controlling, 5, controlling, 10));
    try std.testing.expectEqual(RoleConflict.send_487, resolveRoleConflict(controlling, 7, controlling, 7));

    // Same controlled role: the higher tiebreaker switches to controlling.
    try std.testing.expectEqual(RoleConflict.switch_role, resolveRoleConflict(controlled, 10, controlled, 5));
    try std.testing.expectEqual(RoleConflict.send_487, resolveRoleConflict(controlled, 5, controlled, 10));

    // Opposite roles and a missing attribute never conflict.
    try std.testing.expectEqual(RoleConflict.none, resolveRoleConflict(controlling, 5, controlled, 10));
    try std.testing.expectEqual(RoleConflict.none, resolveRoleConflict(controlled, 10, controlling, 5));
    try std.testing.expectEqual(RoleConflict.none, resolveRoleConflict(controlling, 5, null, null));
}

test "consent expires without responses" {
    var consent: Consent = .{};
    try std.testing.expect(!consent.isFresh(0, 1_000));
    try std.testing.expect(consent.needsRequest(0, 100));
    try std.testing.expect(consent.remainingMs(0, 1_000) == null);

    consent.markSent();
    consent.onResponse(1_000_000_000);
    try std.testing.expect(consent.isFresh(1_500_000_000, 1_000_000_000));
    try std.testing.expect(!consent.isFresh(2_001_000_000, 1_000_000_000));
    try std.testing.expect(!consent.needsRequest(1_050_000_000, 100_000_000));
    try std.testing.expect(consent.needsRequest(1_100_000_000, 100_000_000));
    try std.testing.expectEqual(@as(?i64, 500), consent.remainingMs(1_500_000_000, 1_000_000_000));
}

test "487 response carries ERROR-CODE and integrity" {
    const gpa = std.testing.allocator;
    const transaction_id: [12]u8 = @splat(0x3c);

    const message = try buildRoleConflictResponse(gpa, transaction_id, "secret");
    defer gpa.free(message);

    try std.testing.expect(stun.verifyIntegrity(message, "secret"));
    try std.testing.expect(stun.verifyFingerprint(message));

    var parsed = try stun.parse(gpa, message);
    defer parsed.deinit(gpa);
    try std.testing.expectEqual(stun.Class.error_response, parsed.class);
    const code = parsed.attribute(stun.attribute_kind.error_code).?;
    try std.testing.expectEqual(@as(u32, 0x0000_0457), std.mem.readInt(u32, code[0..4], .big));
}

test "credentials follow RFC 8445 section 5.3" {
    try std.testing.expect(isValidCredentials("aQ1x", "aPassword0123456789abc"));
    try std.testing.expect(isValidCredentials("ab+/", "aPassword0123456789abc"));

    try std.testing.expect(!isValidCredentials("abc", "aPassword0123456789abc"));
    try std.testing.expect(!isValidCredentials("aQ1x", "too-short"));
    try std.testing.expect(!isValidCredentials("aQ1=", "aPassword0123456789abc"));
    try std.testing.expect(!isValidCredentials("aQ1x", "aPassword0123456789a="));
}

test "restart rotates both credentials and keeps the role" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var session = try Session.init(io, .controlling, 0x0102_0304_0506_0708);
    try std.testing.expectEqual(@as(u32, 0), session.local.generation);
    try std.testing.expectEqual(@as(usize, 8), session.local.ufrag_len);
    try std.testing.expectEqual(@as(usize, 24), session.local.password_len);
    try std.testing.expect(isValidCredentials(session.local.ufragText(), session.local.passwordText()));

    var old_ufrag: [max_credential_length]u8 = undefined;
    var old_password: [max_credential_length]u8 = undefined;
    const old_ufrag_len = session.local.ufrag_len;
    const old_password_len = session.local.password_len;
    @memcpy(old_ufrag[0..old_ufrag_len], session.local.ufragText());
    @memcpy(old_password[0..old_password_len], session.local.passwordText());

    session.consent.onResponse(0);
    try std.testing.expect(session.consent.isFresh(0, 1_000));

    try session.restart(io);

    try std.testing.expectEqual(@as(u32, 1), session.local.generation);
    try std.testing.expect(!std.mem.eql(u8, old_ufrag[0..old_ufrag_len], session.local.ufragText()));
    try std.testing.expect(!std.mem.eql(u8, old_password[0..old_password_len], session.local.passwordText()));
    // Roles are the one thing a restart keeps (RFC 8445 section 9).
    try std.testing.expectEqual(Role.controlling, session.role);
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), session.tiebreaker);
    try std.testing.expect(session.consent.remainingMs(0, 1_000) == null);
}

test "new remote credentials restart the session exactly once" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var session = try Session.init(io, .controlled, 7);
    try std.testing.expectEqual(RemoteUpdate.initial, try session.updateRemote(io, "peer1", "peerPassword0123456789"));
    try std.testing.expectEqual(@as(u32, 0), session.local.generation);
    try std.testing.expectEqual(RemoteUpdate.unchanged, try session.updateRemote(io, "peer1", "peerPassword0123456789"));
    try std.testing.expectEqual(@as(u32, 0), session.local.generation);

    try std.testing.expectEqual(RemoteUpdate.restarted, try session.updateRemote(io, "peer2", "peerPassword9876543210"));
    try std.testing.expectEqual(@as(u32, 1), session.local.generation);
    try std.testing.expectEqual(@as(u32, 1), session.remote.generation);

    try std.testing.expectError(
        error.InvalidCredentials,
        session.updateRemote(io, "abc", "peerPassword0123456789"),
    );

    // A locally initiated restart must not bump the generation again when the
    // peer's answer carries its new credentials.
    var initiator = try Session.init(io, .controlling, 9);
    _ = try initiator.updateRemote(io, "peerX", "peerPassword0123456789");
    try initiator.restart(io);
    try std.testing.expect(initiator.awaiting_remote);
    try std.testing.expectEqual(@as(u32, 1), initiator.local.generation);
    try std.testing.expectEqual(RemoteUpdate.restarted, try initiator.updateRemote(io, "peerY", "peerPassword9876543210"));
    try std.testing.expectEqual(@as(u32, 1), initiator.local.generation);
    try std.testing.expect(!initiator.awaiting_remote);
}

test "username must match the current ufrag pair" {
    // The sender built "Rm2:Lq1" from its (remote, local) view; the receiver
    // checks first half = its local ufrag, second half = its remote ufrag.
    try std.testing.expect(usernameMatches("Rm2:Lq1", "Rm2", "Lq1"));
    try std.testing.expect(!usernameMatches("Rm2:OLD", "Rm2", "Lq1"));
    try std.testing.expect(!usernameMatches("OLD:Lq1", "Rm2", "Lq1"));
    try std.testing.expect(!usernameMatches("no-colon", "Rm2", "Lq1"));
}

test "TCP pairing only allows active-passive and so-so" {
    try std.testing.expect(tcpPairingAllowed(.active, .passive));
    try std.testing.expect(tcpPairingAllowed(.passive, .active));
    try std.testing.expect(tcpPairingAllowed(.so, .so));

    try std.testing.expect(!tcpPairingAllowed(.active, .active));
    try std.testing.expect(!tcpPairingAllowed(.passive, .passive));
    try std.testing.expect(!tcpPairingAllowed(.active, .so));
    try std.testing.expect(!tcpPairingAllowed(.passive, .so));
}

test "TCP checklist drops illegal directions and passive locals" {
    const gpa = std.testing.allocator;

    var local = [_]Candidate{
        try testCandidate(gpa, "la", 1, .tcp, 2128609279, ipv4(.{ 10, 0, 0, 1 }, 9), .host),
        try testCandidate(gpa, "lp", 1, .tcp, 2124414975, ipv4(.{ 10, 0, 0, 1 }, 5000), .host),
        try testCandidate(gpa, "lu", 1, .tcp, 2120220671, ipv4(.{ 10, 0, 0, 1 }, 5002), .host),
    };
    local[0].tcp_type = .active;
    local[1].tcp_type = .passive;
    defer {
        for (&local) |*candidate| candidate.deinit(gpa);
    }

    var remote = [_]Candidate{
        try testCandidate(gpa, "rp", 1, .tcp, 2124414975, ipv4(.{ 10, 0, 0, 2 }, 5000), .host),
        try testCandidate(gpa, "ra", 1, .tcp, 2128609279, ipv4(.{ 10, 0, 0, 2 }, 9), .host),
        try testCandidate(gpa, "ru", 1, .tcp, 2120220671, ipv4(.{ 10, 0, 0, 2 }, 5002), .host),
    };
    remote[0].tcp_type = .passive;
    remote[1].tcp_type = .active;
    defer {
        for (&remote) |*candidate| candidate.deinit(gpa);
    }

    // Active local + passive remote is the only combination the sender uses.
    var active_side = try Checklist.init(gpa, local[0..1], remote[0..1], true);
    defer active_side.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), active_side.pairs.len);
    try std.testing.expectEqual(@as(usize, 1), active_side.countState(.waiting));

    // The passive side answers checks but never sends them.
    var passive_side = try Checklist.init(gpa, local[1..2], remote[0..1], false);
    defer passive_side.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), passive_side.pairs.len);

    // Active/active is not a legal TCP pair; neither is a missing tcptype.
    var same_direction = try Checklist.init(gpa, local[0..1], remote[1..2], true);
    defer same_direction.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), same_direction.pairs.len);

    try std.testing.expectEqual(Pairing.tcp_type_missing, pairingStatus(&local[2], &remote[0]));
    var no_type = try Checklist.init(gpa, local[2..3], remote[0..1], true);
    defer no_type.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), no_type.pairs.len);
}
