//! SCTP stream reconfiguration (RFC 6525): add streams and reset SSNs.
//!
//! RE-CONFIG carries one parameter per chunk. Adding streams grows the
//! association without a restart; resetting a stream returns its outgoing SSN
//! to 0 and records the Last TSN the peer assigned, so both ends agree on the
//! new numbering.
//!
//!   1. Add Outgoing (4) and Add Incoming (2) requests, encoded and decoded;
//!   2. the engine sends two ordered messages on stream 0 -> SSN 0, 1;
//!   3. an Outgoing SSN Reset Request for stream 0 is applied -> SSN 0 again;
//!   4. the next send reuses SSN 0;
//!   5. a Re-configuration Response reports `performed`.
//!
//!   rtc-zig run ch07/30_sctp_reconfig

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const sctp = @import("../../rtc/sctp.zig");
const runtime = @import("../../rtc/sctp_runtime.zig");

pub fn run(ctx: Context) !void {
    if (args.flag(ctx.args, "--help")) return writeUsage(ctx.stdout);

    const gpa = ctx.gpa;

    // --- 1. Add streams ---------------------------------------------------
    const add_outgoing = try sctp.buildAddStreamsChunk(gpa, 7, 4, false);
    defer gpa.free(add_outgoing);
    const add_incoming = try sctp.buildAddStreamsChunk(gpa, 8, 2, true);
    defer gpa.free(add_incoming);

    const outgoing_request = try sctp.parseAddStreams(chunkFromBytes(add_outgoing));
    const incoming_request = try sctp.parseAddStreams(chunkFromBytes(add_incoming));
    try ctx.stdout.print(
        "add      : outgoing {d} B (req {d}, +{d} streams), incoming {d} B (req {d}, +{d} streams)\n",
        .{
            add_outgoing.len,
            outgoing_request.request_sequence,
            outgoing_request.count,
            add_incoming.len,
            incoming_request.request_sequence,
            incoming_request.count,
        },
    );

    // --- 2. Two ordered messages on stream 0 -----------------------------
    var engine = runtime.Engine.init(gpa, 5000, 1200);
    defer engine.deinit();

    const first = try engine.send(0, false, sctp.ppid.webrtc_string, "first", 100, 0);
    gpa.free(first);
    const second = try engine.send(0, false, sctp.ppid.webrtc_string, "second", 100, 0);
    gpa.free(second);
    try ctx.stdout.print("send     : stream 0 SSN 0 and 1, next SSN {d}, next TSN {d}\n", .{
        engine.streamSequence(0),
        engine.next_tsn,
    });

    // --- 3. Outgoing SSN Reset Request -----------------------------------
    const last_tsn = engine.next_tsn - 1;
    const reset_chunk = try sctp.buildOutgoingResetChunk(gpa, 9, 0, last_tsn, &[_]u16{0});
    defer gpa.free(reset_chunk);
    var reset = try sctp.parseOutgoingReset(gpa, chunkFromBytes(reset_chunk));
    defer reset.deinit(gpa);

    try ctx.stdout.print(
        "reset    : chunk {d} B, req {d}, last TSN {d}, streams",
        .{ reset_chunk.len, reset.request_sequence, reset.last_tsn },
    );
    for (reset.streams) |stream_id| try ctx.stdout.print(" {d}", .{stream_id});
    try ctx.stdout.writeByte('\n');

    engine.applyOutgoingReset(reset.streams, reset.last_tsn);
    try ctx.stdout.print("applied  : stream 0 SSN {d}, last reset TSN {d}, resets {d}\n", .{
        engine.streamSequence(0),
        engine.last_reset_tsn,
        engine.stream_resets,
    });

    // --- 4. The next message restarts at SSN 0 ---------------------------
    const after_reset = try engine.send(0, false, sctp.ppid.webrtc_string, "after reset", 100, 1);
    gpa.free(after_reset);
    try ctx.stdout.print("resend   : stream 0 SSN used 0, next SSN {d}, TSN {d}\n", .{
        engine.streamSequence(0),
        engine.next_tsn,
    });

    // --- 5. Response and growing the association -------------------------
    const response_chunk = try sctp.buildReconfigResponseChunk(gpa, 9, sctp.reconfig.result.performed);
    defer gpa.free(response_chunk);
    const response = try sctp.parseReconfigResponse(chunkFromBytes(response_chunk));
    try ctx.stdout.print("response : {d} B, for request {d}, result {d} ({s})\n", .{
        response_chunk.len,
        response.response_sequence,
        response.result,
        resultName(response.result),
    });

    engine.outbound_streams = 10;
    engine.inbound_streams = 2;
    try ctx.stdout.print(
        "grow     : outbound {d} + {d} = {d}, inbound {d} + {d} = {d}\n",
        .{
            10,
            outgoing_request.count,
            engine.addOutboundStreams(outgoing_request.count),
            2,
            incoming_request.count,
            engine.addInboundStreams(incoming_request.count),
        },
    );
}

fn chunkFromBytes(bytes: []const u8) sctp.Chunk {
    const length = std.mem.readInt(u16, bytes[2..4], .big);
    return .{
        .kind = bytes[0],
        .flags = bytes[1],
        .value = bytes[4..][0 .. length - sctp.chunk_header_length],
    };
}

fn resultName(result: u32) []const u8 {
    return switch (result) {
        sctp.reconfig.result.nothing_to_do => "nothing to do",
        sctp.reconfig.result.performed => "performed",
        sctp.reconfig.result.denied => "denied",
        sctp.reconfig.result.wrong_ssn => "wrong SSN",
        sctp.reconfig.result.request_in_progress => "request in progress",
        sctp.reconfig.result.bad_sequence => "bad sequence",
        sctp.reconfig.result.in_progress => "in progress",
        else => "unknown",
    };
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Add streams and reset SSNs with SCTP RE-CONFIG (RFC 6525).
        \\
        \\Usage:
        \\  rtc-zig run ch07/30_sctp_reconfig
        \\
    );
}
