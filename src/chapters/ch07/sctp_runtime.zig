//! SCTP send-side runtime: congestion control, RTO, retransmission, stream
//! reset and partial reliability.
//!
//! `ch07/09_sctp` covers the wire format and the receiver. This lesson drives
//! the state a live sender needs, with an injected clock:
//!
//!   1. slow start and congestion avoidance on the congestion window;
//!   2. RTO estimation and exponential backoff;
//!   3. three missing reports leading to a fast retransmission, then a
//!      timeout that collapses cwnd;
//!   4. RE-CONFIG outgoing reset request/response, and SSNs back to 0;
//!   5. FORWARD-TSN abandoning one stream message while later messages are
//!      still delivered.
//!
//!   rtc-zig run ch07/23_sctp_runtime

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const sctp = @import("../../rtc/sctp.zig");
const runtime = @import("../../rtc/sctp_runtime.zig");

const mtu: u32 = 1200;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    try ctx.stdout.print("mtu    : {d} B, RFC 4960 initial cwnd {d} B\n", .{
        mtu,
        runtime.Congestion.init(mtu).cwnd,
    });

    // --- 1. Congestion window --------------------------------------------
    var congestion = runtime.Congestion.init(mtu);
    try ctx.stdout.writeAll("cwnd   :");
    for (0..3) |step| {
        congestion.onAck(mtu);
        try ctx.stdout.print(" ack{d} -> {d}", .{ step + 1, congestion.cwnd });
    }
    try ctx.stdout.writeAll("\n");

    var avoidance = runtime.Congestion.initWith(mtu, 5000, 4800);
    avoidance.onAck(2400);
    try ctx.stdout.print("avoid  : ack 2400 -> cwnd {d} (below one cwnd)\n", .{avoidance.cwnd});
    avoidance.onAck(3000);
    try ctx.stdout.print("         ack 3000 -> cwnd {d}, partial {d}\n", .{
        avoidance.cwnd,
        avoidance.partial_bytes_acked,
    });

    var collapse = runtime.Congestion.initWith(mtu, 9000, 8000);
    collapse.onFastRetransmit();
    try ctx.stdout.print("fast   : cwnd {d}, ssthresh {d}\n", .{ collapse.cwnd, collapse.ssthresh });
    collapse.onTimeout();
    try ctx.stdout.print("timeout: cwnd {d}, ssthresh {d}\n", .{ collapse.cwnd, collapse.ssthresh });

    // --- 2. RTO estimator -------------------------------------------------
    var rto = runtime.RtoEstimator{};
    rto.sample(100);
    try ctx.stdout.print("rto    : sample 100 ms -> {d} ms (minimum)\n", .{rto.current_ms});
    rto.sample(300);
    try ctx.stdout.print("         sample 300 ms -> {d} ms\n", .{rto.current_ms});
    rto.current_ms = 1000;
    rto.onTimeout();
    const first_backoff = rto.current_ms;
    rto.onTimeout();
    try ctx.stdout.print("         backoff 1000 -> {d} -> {d} ms\n", .{ first_backoff, rto.current_ms });

    // --- 3. Sending, SACK and retransmission -----------------------------
    var engine = runtime.Engine.init(ctx.gpa, 100, mtu);
    defer engine.deinit();

    try ctx.stdout.writeAll("\nsend   :");
    for ([_][]const u8{ "one", "two", "three" }) |payload| {
        const chunks = try engine.send(0, false, 51, payload, 1000, 0);
        defer ctx.gpa.free(chunks);
        try ctx.stdout.print(" {s}={d} B", .{ payload, chunks.len });
    }
    try ctx.stdout.print(" (TSNs 100..102, stream 0 SSN 0..2)\n", .{});

    // TSN 100 and 102 are acknowledged; 101 is missing.
    var gaps = [_]sctp.GapBlock{.{ .start = 2, .end = 2 }};
    var duplicates: [0]u32 = .{};
    const sack = sctp.Sack{
        .cumulative_tsn = 100,
        .rwnd = 65535,
        .gaps = &gaps,
        .duplicates = &duplicates,
    };

    for (0..3) |report| {
        var outcome = try engine.onSack(sack, 20);
        defer outcome.deinit(ctx.gpa);
        try ctx.stdout.print(
            "sack   : report {d}: acked {d} chunk(s)/{d} B, fast retransmit {s}\n",
            .{
                report + 1,
                outcome.acked_chunks,
                outcome.acked_bytes,
                if (outcome.fast_retransmit != null) "yes" else "no",
            },
        );
    }

    engine.rto.current_ms = 1000;
    const timed_out = (try engine.poll(2000)) orelse return error.TestUnexpectedResult;
    defer ctx.gpa.free(timed_out);
    try ctx.stdout.print(
        "timer  : +1000 ms -> retransmit {d} chunk(s)/{d} B, cwnd {d}, ssthresh {d}, rto {d} ms\n",
        .{
            engine.segments.items.len,
            timed_out.len,
            engine.congestion.cwnd,
            engine.congestion.ssthresh,
            engine.rto.current_ms,
        },
    );

    // --- 4. RE-CONFIG outgoing reset -------------------------------------
    const reset_chunk = try sctp.buildOutgoingResetChunk(
        ctx.gpa,
        7,
        6,
        engine.next_tsn - 1,
        &[_]u16{0},
    );
    defer ctx.gpa.free(reset_chunk);

    var reset = try sctp.parseOutgoingReset(ctx.gpa, chunkView(reset_chunk));
    defer reset.deinit(ctx.gpa);

    try ctx.stdout.print(
        "\nreconfig: OUT-REQ chunk {d} B, req seq {d}, resp seq {d}, last TSN {d}, streams {d}\n",
        .{
            reset_chunk.len,
            reset.request_sequence,
            reset.response_sequence,
            reset.last_tsn,
            reset.streams.len,
        },
    );

    try ctx.stdout.print("          stream 0 next SSN before reset: {d}\n", .{engine.streamSequence(0)});
    engine.resetStreams(reset.streams);
    try ctx.stdout.print("          stream 0 next SSN after reset: {d}\n", .{engine.streamSequence(0)});

    const response_chunk = try sctp.buildReconfigResponseChunk(
        ctx.gpa,
        reset.request_sequence,
        sctp.reconfig.result.performed,
    );
    defer ctx.gpa.free(response_chunk);
    const response = try sctp.parseReconfigResponse(chunkView(response_chunk));
    try ctx.stdout.print(
        "          RESP chunk {d} B, seq {d}, result {d} (performed)\n",
        .{ response_chunk.len, response.response_sequence, response.result },
    );

    const after_reset = try engine.send(0, false, 51, "fresh", 1000, 2100);
    defer ctx.gpa.free(after_reset);
    try ctx.stdout.print(
        "          next message after reset uses SSN 0 (now {d}), {d} B\n",
        .{ engine.streamSequence(0), after_reset.len },
    );

    // --- 5. FORWARD-TSN / partial reliability ----------------------------
    var receiver = sctp.Receiver.init(ctx.gpa, 200);
    defer receiver.deinit();

    var messages: std.ArrayList(sctp.Message) = .empty;
    defer {
        for (messages.items) |*message| message.deinit(ctx.gpa);
        messages.deinit(ctx.gpa);
    }

    const keep = try sctp.buildDataChunk(ctx.gpa, sctp.data_flags.beginning | sctp.data_flags.ending, 200, 0, 0, 51, "keep");
    defer ctx.gpa.free(keep);
    try receiver.receive(chunkView(keep), &messages);

    const dropped = try sctp.buildDataChunk(ctx.gpa, sctp.data_flags.beginning | sctp.data_flags.ending, 202, 0, 1, 51, "abandoned");
    defer ctx.gpa.free(dropped);
    try receiver.receive(chunkView(dropped), &messages);

    const later = try sctp.buildDataChunk(ctx.gpa, sctp.data_flags.beginning | sctp.data_flags.ending, 203, 0, 2, 51, "after");
    defer ctx.gpa.free(later);
    try receiver.receive(chunkView(later), &messages);

    try receiver.forwardTsn(201, &[_]sctp.SkippedStream{.{ .stream_id = 0, .stream_sequence = 1 }}, &messages);
    try ctx.stdout.print(
        "\nforward: TSN 201 skipped, stream 0 SSN 1 abandoned; delivered {d} message(s):",
        .{messages.items.len},
    );
    for (messages.items) |message| {
        try ctx.stdout.print(" \"{s}\"", .{message.payload});
    }
    try ctx.stdout.print(", next TSN {d}, forwarded {d}\n", .{
        receiver.next_expected_tsn,
        receiver.forwarded,
    });
}

fn chunkView(bytes: []const u8) sctp.Chunk {
    const length = std.mem.readInt(u16, bytes[2..4], .big);
    return .{
        .kind = bytes[0],
        .flags = bytes[1],
        .value = bytes[4..][0 .. length - sctp.chunk_header_length],
    };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Drive the SCTP send-side runtime: congestion window, RTO backoff,
        \\fast retransmit, T3-rtx, RE-CONFIG stream reset and FORWARD-TSN.
        \\
        \\Usage:
        \\  rtc-zig run ch07/23_sctp_runtime
        \\
    );
}

test "lesson builds a reset chunk the parser accepts" {
    const gpa = std.testing.allocator;
    const chunk = try sctp.buildOutgoingResetChunk(gpa, 1, 0, 42, &[_]u16{0});
    defer gpa.free(chunk);
    var reset = try sctp.parseOutgoingReset(gpa, chunkView(chunk));
    defer reset.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 42), reset.last_tsn);
}
