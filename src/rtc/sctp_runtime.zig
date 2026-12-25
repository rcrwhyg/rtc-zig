//! SCTP send-side runtime: congestion window, RTO estimation, retransmission
//! timers, fast retransmit and stream reset sequencing.
//!
//! `sctp.zig` is the wire format and the receiver. This module is the state a
//! live sender needs, still without sockets so the lesson can drive time:
//!
//!   - congestion control (RFC 4960 section 7.2): slow start, congestion
//!     avoidance, fast retransmit and timeout collapse;
//!   - RTO estimation (RFC 4960 section 6.3.1): srtt/rttvar and exponential
//!     backoff, clamped to 1..60 s;
//!   - a retransmission queue with per-TSN timestamps and missing reports;
//!   - stream sequence bookkeeping, including reset to SSN 0 after a RE-CONFIG
//!     response.
//!
//! `engine.poll(now)` performs the T3-rtx expiry check; the caller decides
//! when to call it, which keeps tests free of sleeps.

const std = @import("std");
const sctp = @import("sctp.zig");

pub const Error = sctp.Error || error{ Congested, InvalidChunk };

pub const Congestion = struct {
    cwnd: u32,
    ssthresh: u32,
    mtu: u32,
    /// Bytes currently in flight.
    flight: u32 = 0,
    partial_bytes_acked: u32 = 0,

    pub fn init(mtu: u32) Congestion {
        const initial = @min(4 * mtu, @max(2 * mtu, 4380));
        return .{ .cwnd = initial, .ssthresh = std.math.maxInt(u32), .mtu = mtu };
    }

    pub fn initWith(mtu: u32, cwnd: u32, ssthresh: u32) Congestion {
        return .{ .cwnd = cwnd, .ssthresh = ssthresh, .mtu = mtu };
    }

    pub fn canSend(self: *const Congestion, bytes: u32) bool {
        return self.flight + bytes <= self.cwnd;
    }

    /// RFC 4960 section 7.2.1/7.2.2.
    pub fn onAck(self: *Congestion, bytes_acked: u32) void {
        if (bytes_acked == 0) return;
        self.flight -|= bytes_acked;

        if (self.cwnd <= self.ssthresh) {
            self.cwnd += @min(bytes_acked, self.mtu);
            return;
        }

        self.partial_bytes_acked += bytes_acked;
        while (self.partial_bytes_acked >= self.cwnd) {
            self.partial_bytes_acked -= self.cwnd;
            self.cwnd += self.mtu;
        }
    }

    /// RFC 4960 section 7.2.4: three missing reports.
    pub fn onFastRetransmit(self: *Congestion) void {
        self.ssthresh = @max(self.cwnd / 2, 4 * self.mtu);
        self.cwnd = self.ssthresh;
        self.partial_bytes_acked = 0;
    }

    /// RFC 4960 section 7.2.3: T3-rtx expiry.
    pub fn onTimeout(self: *Congestion) void {
        self.ssthresh = @max(self.cwnd / 2, 4 * self.mtu);
        self.cwnd = self.mtu;
        self.partial_bytes_acked = 0;
    }
};

pub const RtoEstimator = struct {
    pub const initial_ms: i64 = 3000;
    pub const min_ms: i64 = 1000;
    pub const max_ms: i64 = 60000;

    srtt: f64 = 0,
    rttvar: f64 = 0,
    current_ms: i64 = initial_ms,
    samples: usize = 0,
    timeouts: usize = 0,

    pub fn sample(self: *RtoEstimator, rtt_ms: f64) void {
        if (self.samples == 0) {
            self.srtt = rtt_ms;
            self.rttvar = rtt_ms / 2.0;
        } else {
            self.rttvar = 0.75 * self.rttvar + 0.25 * @abs(self.srtt - rtt_ms);
            self.srtt = 0.875 * self.srtt + 0.125 * rtt_ms;
        }
        self.samples += 1;

        const raw = self.srtt + 4.0 * self.rttvar;
        const clamped = std.math.clamp(raw, @as(f64, @floatFromInt(min_ms)), @as(f64, @floatFromInt(max_ms)));
        self.current_ms = @intFromFloat(clamped);
    }

    pub fn onTimeout(self: *RtoEstimator) void {
        self.timeouts += 1;
        self.current_ms = @min(self.current_ms * 2, max_ms);
    }
};

pub const Segment = struct {
    tsn: u32,
    /// Complete padded DATA chunk.
    bytes: []u8,
    sent_at_ms: i64,
    transmissions: u8 = 1,
    missing_reports: u8 = 0,
};

pub const StreamState = struct {
    id: u16,
    next_sequence: u16 = 0,
};

pub const AckOutcome = struct {
    acked_bytes: u32 = 0,
    acked_chunks: usize = 0,
    /// Set when three missing reports triggered a retransmission; owned.
    fast_retransmit: ?[]u8 = null,

    pub fn deinit(self: *AckOutcome, gpa: std.mem.Allocator) void {
        if (self.fast_retransmit) |bytes| gpa.free(bytes);
        self.* = .{};
    }
};

// ---------------------------------------------------------------------------
// Path MTU discovery (RFC 8899 style probes)
// ---------------------------------------------------------------------------

/// Packetization-layer PMTU discovery with padded probes. `base` is the largest
/// size known to pass, `ceiling` the largest size still worth trying and `max`
/// the configured upper bound. Probing is a binary search so a 1280 -> 1500
/// climb takes about eight probes.
pub const PathMtu = struct {
    /// SCTP common header (12) + UDP (8) + IPv4 (20). Callers using another
    /// encapsulation adjust this.
    pub const default_overhead: u16 = 40;
    pub const data_chunk_header: usize = 16;

    base: u16,
    ceiling: u16,
    max: u16,
    overhead: u16 = default_overhead,
    probes: u32 = 0,
    acks: u32 = 0,
    losses: u32 = 0,

    pub fn init(base: u16, max: u16) PathMtu {
        const aligned_max = max & ~@as(u16, 3);
        return .{ .base = base, .ceiling = aligned_max, .max = aligned_max };
    }

    /// Next probe size (aligned to 4 bytes), or null once the search is done.
    pub fn nextProbe(self: *PathMtu) ?u16 {
        if (self.base >= self.ceiling) return null;
        const distance = self.ceiling - self.base;
        const mid = self.base + (distance + 1) / 2;
        const aligned = (mid + 3) & ~@as(u16, 3);
        const probe = @min(aligned, self.ceiling);
        if (probe <= self.base) return null;
        return probe;
    }

    pub fn onAck(self: *PathMtu, size: u16) void {
        self.acks += 1;
        if (size > self.base) self.base = @min(size, self.max);
    }

    pub fn onLost(self: *PathMtu, size: u16) void {
        self.losses += 1;
        if (size == 0) return;
        const below = @max(self.base, size - 1);
        self.ceiling = below & ~@as(u16, 3);
        if (self.ceiling < self.base) self.ceiling = self.base;
    }

    pub fn effective(self: *const PathMtu) u16 {
        return self.base;
    }

    /// Largest DATA payload that fits with `reserved` extra bytes of headers
    /// (for example an AUTH chunk).
    pub fn payloadLimit(self: *const PathMtu, reserved: usize) ?usize {
        const total = @as(usize, self.base);
        const fixed = @as(usize, self.overhead) + data_chunk_header + reserved;
        if (total <= fixed) return null;
        return total - fixed;
    }
};

// ---------------------------------------------------------------------------
// Heartbeats and multiple paths
// ---------------------------------------------------------------------------

pub const Path = struct {
    id: u8,
    active: bool = true,
    rto: RtoEstimator = .{},
    mtu: PathMtu,
    last_probe_ms: i64 = std.math.minInt(i64),
    last_ack_ms: i64 = std.math.minInt(i64),
    failures: u8 = 0,
    probes_sent: u32 = 0,
    probes_acked: u32 = 0,

    pub fn needsProbe(self: *const Path, now_ms: i64, interval_ms: i64) bool {
        if (!self.active) return false;
        return now_ms - self.last_probe_ms >= interval_ms;
    }

    pub fn markProbe(self: *Path, now_ms: i64) void {
        self.last_probe_ms = now_ms;
        self.probes_sent += 1;
    }
};

/// A set of paths with one primary. Heartbeats feed per-path RTT estimators;
/// after `max_failures` consecutive timeouts the path is marked inactive and
/// the primary moves to the best remaining path (RFC 4960 section 7.2).
pub const PathSet = struct {
    gpa: std.mem.Allocator,
    paths: std.ArrayList(Path),
    primary_id: u8,
    max_failures: u8 = 3,
    failovers: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, ids: []const u8) Error!PathSet {
        if (ids.len == 0) return error.InvalidChunk;
        var paths: std.ArrayList(Path) = .empty;
        errdefer paths.deinit(gpa);
        for (ids) |id| {
            try paths.append(gpa, .{ .id = id, .mtu = PathMtu.init(1280, 1500) });
        }
        return .{ .gpa = gpa, .paths = paths, .primary_id = ids[0] };
    }

    pub fn deinit(self: *PathSet) void {
        self.paths.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn path(self: *PathSet, id: u8) ?*Path {
        for (self.paths.items) |*candidate| {
            if (candidate.id == id) return candidate;
        }
        return null;
    }

    pub fn primary(self: *PathSet) *Path {
        return self.path(self.primary_id).?;
    }

    pub fn markProbe(self: *PathSet, id: u8, now_ms: i64) void {
        const target = self.path(id) orelse return;
        target.markProbe(now_ms);
    }

    /// Records a heartbeat acknowledgement: RTT sample, clear the failure
    /// counter, re-activate and re-elect the primary if a better path exists.
    pub fn onProbeAck(self: *PathSet, id: u8, rtt_ms: f64, now_ms: i64) void {
        const target = self.path(id) orelse return;
        target.rto.sample(rtt_ms);
        target.failures = 0;
        target.active = true;
        target.last_ack_ms = now_ms;
        target.probes_acked += 1;
        self.selectPrimary();
    }

    /// Returns true when the path was declared failed and the primary moved.
    pub fn onProbeTimeout(self: *PathSet, id: u8, now_ms: i64) bool {
        _ = now_ms;
        const target = self.path(id) orelse return false;
        if (target.failures < 255) target.failures += 1;
        if (target.failures < self.max_failures) return false;

        target.active = false;
        if (self.primary_id != id) return false;
        self.failover();
        return true;
    }

    fn failover(self: *PathSet) void {
        var best: ?*Path = null;
        for (self.paths.items) |*candidate| {
            if (!candidate.active) continue;
            if (candidate.id == self.primary_id) continue;
            if (best == null or betterPath(candidate, best.?)) best = candidate;
        }
        if (best) |chosen| {
            self.primary_id = chosen.id;
            self.failovers += 1;
        }
    }

    fn selectPrimary(self: *PathSet) void {
        // Elect the active path with the lowest smoothed RTT. Paths without a
        // sample cannot win, so the initial primary survives until heartbeats
        // have produced measurements.
        var best: ?*Path = null;
        for (self.paths.items) |*candidate| {
            if (!candidate.active) continue;
            if (candidate.rto.samples == 0) continue;
            if (best == null or candidate.rto.srtt < best.?.rto.srtt) best = candidate;
        }
        if (best) |chosen| self.primary_id = chosen.id;
    }
};

fn betterPath(candidate: *const Path, current: *const Path) bool {
    if (candidate.rto.samples == 0 and current.rto.samples == 0) return candidate.id < current.id;
    if (candidate.rto.samples == 0) return false;
    if (current.rto.samples == 0) return true;
    return candidate.rto.srtt < current.rto.srtt;
}

pub const Engine = struct {
    gpa: std.mem.Allocator,
    next_tsn: u32,
    streams: std.ArrayList(StreamState),
    segments: std.ArrayList(Segment),
    congestion: Congestion,
    rto: RtoEstimator,
    outbound_streams: u16 = 65535,
    inbound_streams: u16 = 65535,
    /// Largest Last TSN seen in an outgoing reset request.
    last_reset_tsn: u32 = 0,
    stream_resets: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, initial_tsn: u32, mtu: u32) Engine {
        return .{
            .gpa = gpa,
            .next_tsn = initial_tsn,
            .streams = .empty,
            .segments = .empty,
            .congestion = Congestion.init(mtu),
            .rto = .{},
        };
    }

    pub fn deinit(self: *Engine) void {
        for (self.segments.items) |segment| self.gpa.free(segment.bytes);
        self.segments.deinit(self.gpa);
        self.streams.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn streamSequence(self: *const Engine, stream_id: u16) u16 {
        for (self.streams.items) |stream| {
            if (stream.id == stream_id) return stream.next_sequence;
        }
        return 0;
    }

    fn nextSequence(self: *Engine, stream_id: u16, unordered: bool) Error!u16 {
        if (unordered) return 0;
        for (self.streams.items) |*stream| {
            if (stream.id == stream_id) {
                const sequence = stream.next_sequence;
                stream.next_sequence +%= 1;
                return sequence;
            }
        }
        try self.streams.append(self.gpa, .{ .id = stream_id, .next_sequence = 1 });
        return 0;
    }

    /// Fragments one message into DATA chunks, records them for retransmission
    /// and returns the concatenated chunks.
    pub fn send(
        self: *Engine,
        stream_id: u16,
        unordered: bool,
        ppid: u32,
        payload: []const u8,
        max_chunk_payload: usize,
        now_ms: i64,
    ) Error![]u8 {
        if (payload.len == 0 or max_chunk_payload == 0) return error.InvalidChunk;
        if (!self.congestion.canSend(@intCast(payload.len))) return error.Congested;

        const sequence = try self.nextSequence(stream_id, unordered);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);

        var offset: usize = 0;
        while (offset < payload.len) {
            const take = @min(max_chunk_payload, payload.len - offset);
            var flags: u8 = 0;
            if (unordered) flags |= sctp.data_flags.unordered;
            if (offset == 0) flags |= sctp.data_flags.beginning;
            if (offset + take == payload.len) flags |= sctp.data_flags.ending;

            const tsn = self.next_tsn;
            self.next_tsn +%= 1;

            const chunk = try sctp.buildDataChunk(
                self.gpa,
                flags,
                tsn,
                stream_id,
                sequence,
                ppid,
                payload[offset..][0..take],
            );
            errdefer self.gpa.free(chunk);

            try self.segments.append(self.gpa, .{
                .tsn = tsn,
                .bytes = chunk,
                .sent_at_ms = now_ms,
            });
            try out.appendSlice(self.gpa, chunk);
            self.congestion.flight += @intCast(chunk.len);
            offset += take;
        }

        return out.toOwnedSlice(self.gpa);
    }

    /// Applies a SACK: drops acknowledged segments, samples the RTT and counts
    /// missing reports. Three reports on the same TSN produce a fast
    /// retransmission.
    pub fn onSack(self: *Engine, sack: sctp.Sack, now_ms: i64) Error!AckOutcome {
        var outcome = AckOutcome{};

        var highest_acked = sack.cumulative_tsn;
        for (sack.gaps) |gap| {
            const tsn = sack.cumulative_tsn +% gap.end;
            if (tsn -% highest_acked < 0x8000_0000) highest_acked = tsn;
        }

        var index: usize = 0;
        while (index < self.segments.items.len) {
            const segment = &self.segments.items[index];
            if (sack.acknowledges(segment.tsn)) {
                if (segment.transmissions == 1) {
                    self.rto.sample(@floatFromInt(now_ms - segment.sent_at_ms));
                }
                outcome.acked_bytes += @intCast(segment.bytes.len);
                outcome.acked_chunks += 1;
                self.gpa.free(segment.bytes);
                _ = self.segments.orderedRemove(index);
                continue;
            }

            const distance = highest_acked -% segment.tsn;
            if (distance > 0 and distance < 0x8000_0000) {
                if (segment.missing_reports < 255) segment.missing_reports += 1;
            }
            index += 1;
        }

        if (outcome.acked_bytes > 0) self.congestion.onAck(outcome.acked_bytes);

        var retransmit: std.ArrayList(u8) = .empty;
        defer retransmit.deinit(self.gpa);
        var triggered = false;
        for (self.segments.items) |*segment| {
            if (segment.missing_reports < 3) continue;
            if (!triggered) {
                self.congestion.onFastRetransmit();
                triggered = true;
            }
            segment.missing_reports = 0;
            segment.transmissions +|= 1;
            segment.sent_at_ms = now_ms;
            try retransmit.appendSlice(self.gpa, segment.bytes);
        }
        if (triggered and retransmit.items.len > 0) {
            outcome.fast_retransmit = try retransmit.toOwnedSlice(self.gpa);
        }
        return outcome;
    }

    /// Checks the T3-rtx timer. Returns every outstanding chunk once the RTO
    /// has elapsed since the oldest transmission.
    pub fn poll(self: *Engine, now_ms: i64) Error!?[]u8 {
        if (self.segments.items.len == 0) return null;
        const oldest = self.segments.items[0];
        if (now_ms - oldest.sent_at_ms < self.rto.current_ms) return null;

        self.congestion.onTimeout();
        self.rto.onTimeout();

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        for (self.segments.items) |*segment| {
            segment.transmissions +|= 1;
            segment.sent_at_ms = now_ms;
            segment.missing_reports = 0;
            try out.appendSlice(self.gpa, segment.bytes);
        }
        return try out.toOwnedSlice(self.gpa);
    }

    /// Resets the outgoing SSN of the given streams, or of every stream when
    /// `streams` is empty. Called after a successful RE-CONFIG exchange.
    pub fn resetStreams(self: *Engine, streams: []const u16) void {
        if (streams.len == 0) {
            for (self.streams.items) |*stream| stream.next_sequence = 0;
            self.stream_resets += 1;
            return;
        }
        for (streams) |stream_id| {
            self.resetStream(stream_id);
        }
        self.stream_resets += 1;
    }

    /// RFC 6525 section 5.2: applies an Outgoing SSN Reset Request. `last_tsn`
    /// is the last TSN the peer assigned on the reset streams; new data on
    /// those streams starts again at SSN 0 after the reset completes.
    pub fn applyOutgoingReset(self: *Engine, streams: []const u16, last_tsn: u32) void {
        self.resetStreams(streams);
        if (last_tsn -% self.last_reset_tsn < 0x8000_0000) self.last_reset_tsn = last_tsn;
    }

    /// RFC 6525 section 4.2: the peer granted more outgoing streams.
    pub fn addOutboundStreams(self: *Engine, count: u16) u16 {
        self.outbound_streams +|= count;
        return self.outbound_streams;
    }

    /// Another peer added incoming streams; the counter is informational here
    /// because streams are created lazily on first send.
    pub fn addInboundStreams(self: *Engine, count: u16) u16 {
        self.inbound_streams +|= count;
        return self.inbound_streams;
    }

    fn resetStream(self: *Engine, stream_id: u16) void {
        for (self.streams.items) |*stream| {
            if (stream.id == stream_id) {
                stream.next_sequence = 0;
                return;
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "congestion window grows in slow start and congestion avoidance" {
    var congestion = Congestion.init(1200);
    try std.testing.expectEqual(@as(u32, 4380), congestion.cwnd);
    try std.testing.expect(congestion.ssthresh == std.math.maxInt(u32));

    congestion.onAck(1200);
    try std.testing.expectEqual(@as(u32, 5580), congestion.cwnd);
    congestion.onAck(1200);
    try std.testing.expectEqual(@as(u32, 6780), congestion.cwnd);

    // Above ssthresh, one MTU is added per cwnd bytes acknowledged.
    var avoidance = Congestion.initWith(1200, 5000, 4800);
    avoidance.onAck(2400);
    try std.testing.expectEqual(@as(u32, 5000), avoidance.cwnd);
    avoidance.onAck(3000);
    try std.testing.expectEqual(@as(u32, 6200), avoidance.cwnd);
    try std.testing.expectEqual(@as(u32, 400), avoidance.partial_bytes_acked);

    // Timeout collapses to one MTU; fast retransmit halves.
    var collapse = Congestion.initWith(1200, 9000, 8000);
    collapse.onTimeout();
    try std.testing.expectEqual(@as(u32, 4800), collapse.ssthresh);
    try std.testing.expectEqual(@as(u32, 1200), collapse.cwnd);

    var fast = Congestion.initWith(1200, 9000, 8000);
    fast.onFastRetransmit();
    try std.testing.expectEqual(@as(u32, 4800), fast.cwnd);
    try std.testing.expectEqual(@as(u32, 4800), fast.ssthresh);
}

test "rto follows the RFC estimator and backs off" {
    var rto = RtoEstimator{};
    try std.testing.expectEqual(@as(i64, 3000), rto.current_ms);

    rto.sample(100);
    // srtt=100, rttvar=50 -> 300, clamped to the 1000 ms minimum.
    try std.testing.expectEqual(@as(i64, 1000), rto.current_ms);

    rto.sample(300);
    // rttvar = 0.75*50 + 0.25*100 = 62.5; srtt = 125; 125 + 250 = 375.
    try std.testing.expectEqual(@as(i64, 1000), rto.current_ms);

    rto.current_ms = 1000;
    rto.onTimeout();
    try std.testing.expectEqual(@as(i64, 2000), rto.current_ms);
    rto.onTimeout();
    try std.testing.expectEqual(@as(i64, 4000), rto.current_ms);
    try std.testing.expectEqual(@as(usize, 2), rto.timeouts);
}

test "engine retransmits after three missing reports and on timeout" {
    const gpa = std.testing.allocator;
    var engine = Engine.init(gpa, 100, 1200);
    defer engine.deinit();

    const first = try engine.send(0, false, 51, "one", 1000, 0);
    defer gpa.free(first);
    const second = try engine.send(0, false, 51, "two", 1000, 10);
    defer gpa.free(second);
    const third_message = try engine.send(0, false, 51, "three", 1000, 10);
    defer gpa.free(third_message);

    try std.testing.expectEqual(@as(usize, 3), engine.segments.items.len);
    try std.testing.expectEqual(@as(u16, 3), engine.streamSequence(0));

    // TSN 100 and 102 are acknowledged (gap offset 2), so 101 is reported
    // missing. Three such SACKs trigger a fast retransmission.
    var gaps = [_]sctp.GapBlock{.{ .start = 2, .end = 2 }};
    var duplicates: [0]u32 = .{};
    const sack = sctp.Sack{
        .cumulative_tsn = 100,
        .rwnd = 65535,
        .gaps = &gaps,
        .duplicates = &duplicates,
    };

    var reports: usize = 0;
    while (reports < 2) : (reports += 1) {
        var outcome = try engine.onSack(sack, 20);
        defer outcome.deinit(gpa);
        try std.testing.expect(outcome.fast_retransmit == null);
    }

    var third = try engine.onSack(sack, 30);
    defer third.deinit(gpa);
    try std.testing.expect(third.fast_retransmit != null);
    try std.testing.expect(std.mem.indexOf(u8, third.fast_retransmit.?, "two") != null);

    // The RTO then fires for the still-unacknowledged chunk.
    engine.rto.current_ms = 1000;
    const retransmission = (try engine.poll(2000)) orelse return error.TestUnexpectedResult;
    defer gpa.free(retransmission);
    try std.testing.expect(std.mem.indexOf(u8, retransmission, "two") != null);
    try std.testing.expectEqual(@as(usize, 1), engine.segments.items.len);
    try std.testing.expectEqual(@as(u32, 1200), engine.congestion.cwnd);

    // Reset streams puts the next ordered message back on SSN 0.
    engine.resetStreams(&[_]u16{0});
    try std.testing.expectEqual(@as(u16, 0), engine.streamSequence(0));
}

test "path MTU binary search converges to the ceiling" {
    var mtu = PathMtu.init(1280, 1500);
    var probes: usize = 0;
    while (mtu.nextProbe()) |size| {
        probes += 1;
        if (probes > 16) return error.TestUnexpectedResult;
        mtu.onAck(size);
    }
    try std.testing.expectEqual(@as(u16, 1500), mtu.effective());
    try std.testing.expect(probes <= 8);
    try std.testing.expectEqual(@as(?usize, 1444), mtu.payloadLimit(0));
    try std.testing.expectEqual(@as(?usize, 1420), mtu.payloadLimit(24));
}

test "path MTU stops below the first failing probe" {
    var mtu = PathMtu.init(1280, 1500);
    var probes: usize = 0;
    while (mtu.nextProbe()) |size| {
        probes += 1;
        if (probes > 16) return error.TestUnexpectedResult;
        // The path really supports 1448 bytes.
        if (size > 1448) mtu.onLost(size) else mtu.onAck(size);
    }
    try std.testing.expectEqual(@as(u16, 1448), mtu.effective());
    try std.testing.expect(mtu.losses >= 1);
}

test "heartbeats elect the fastest path and fail over" {
    const gpa = std.testing.allocator;
    var paths = try PathSet.init(gpa, &[_]u8{ 1, 2 });
    defer paths.deinit();

    try std.testing.expectEqual(@as(u8, 1), paths.primary_id);
    paths.markProbe(1, 0);
    paths.onProbeAck(1, 60, 10);
    paths.markProbe(2, 0);
    paths.onProbeAck(2, 10, 10);
    try std.testing.expectEqual(@as(u8, 2), paths.primary_id);

    try std.testing.expect(!paths.onProbeTimeout(2, 1_000));
    try std.testing.expect(!paths.onProbeTimeout(2, 2_000));
    try std.testing.expect(paths.onProbeTimeout(2, 3_000));
    try std.testing.expectEqual(@as(u8, 1), paths.primary_id);
    try std.testing.expect(!paths.path(2).?.active);
    try std.testing.expectEqual(@as(u32, 1), paths.failovers);

    // A later acknowledgement brings the path back and it can win again.
    paths.onProbeAck(2, 5, 4_000);
    try std.testing.expect(paths.path(2).?.active);
    try std.testing.expectEqual(@as(u8, 2), paths.primary_id);
}

test "engine adds streams and applies an outgoing reset" {
    const gpa = std.testing.allocator;
    var engine = Engine.init(gpa, 100, 1200);
    defer engine.deinit();

    const first = try engine.send(0, false, 53, "one", 100, 0);
    gpa.free(first);
    const second = try engine.send(0, false, 53, "two", 100, 0);
    gpa.free(second);
    try std.testing.expectEqual(@as(u16, 2), engine.streamSequence(0));

    engine.applyOutgoingReset(&[_]u16{0}, 101);
    try std.testing.expectEqual(@as(u16, 0), engine.streamSequence(0));
    try std.testing.expectEqual(@as(u32, 101), engine.last_reset_tsn);
    try std.testing.expectEqual(@as(u32, 1), engine.stream_resets);

    engine.outbound_streams = 10;
    try std.testing.expectEqual(@as(u16, 14), engine.addOutboundStreams(4));
    engine.inbound_streams = 2;
    try std.testing.expectEqual(@as(u16, 5), engine.addInboundStreams(3));
}
