//! SDP parse, answer and negotiation (TOC ch07 / 7.2.1-7.2.3, project module).
//!
//! The lesson parses an offer, builds an answer from a small capability list,
//! then intersects the two and prints the selected codecs. Use `--file` to
//! inspect a real SDP; the default is a two-media WebRTC-style offer.
//!
//!   rtc-zig run ch07/02_sdp
//!   rtc-zig run ch07/02_sdp -- --file offer.sdp --out answer.sdp

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const sdp = @import("../../rtc/sdp.zig");

const default_offer =
    \\v=0
    \\o=- 4611731400430051336 2 IN IP4 127.0.0.1
    \\s=-
    \\t=0 0
    \\a=group:BUNDLE 0 1
    \\m=audio 9 UDP/TLS/RTP/SAVPF 111 0
    \\c=IN IP4 0.0.0.0
    \\a=mid:0
    \\a=sendrecv
    \\a=rtcp-mux
    \\a=rtpmap:111 opus/48000/2
    \\a=fmtp:111 minptime=10;useinbandfec=1
    \\a=rtpmap:0 PCMU/8000
    \\m=video 9 UDP/TLS/RTP/SAVPF 96 97
    \\c=IN IP4 0.0.0.0
    \\a=mid:1
    \\a=sendrecv
    \\a=rtcp-mux
    \\a=rtpmap:96 H264/90000
    \\a=fmtp:96 packetization-mode=1;profile-level-id=42e01f
    \\a=rtpmap:97 VP8/90000
    \\
;

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const address = args.value(argv, "--address") orelse "127.0.0.1";
    const audio_port = try args.u16Value(argv, "--audio-port", 5004);
    const video_port = try args.u16Value(argv, "--video-port", 5006);
    const out_path = args.value(argv, "--out");

    const text = if (args.value(argv, "--file")) |path| blk: {
        break :blk std.Io.Dir.cwd().readFileAlloc(
            ctx.io,
            path,
            ctx.gpa,
            .limited(1024 * 1024),
        ) catch |err| {
            try ctx.stdout.print("cannot read '{s}': {s}\n", .{ path, @errorName(err) });
            return;
        };
    } else try ctx.gpa.dupe(u8, default_offer);
    defer ctx.gpa.free(text);

    var offer = sdp.parse(ctx.gpa, text) catch |err| {
        try ctx.stdout.print("cannot parse SDP: {s}\n", .{@errorName(err)});
        return;
    };
    defer offer.deinit(ctx.gpa);

    try ctx.stdout.print("session : v={s}, s={s}, t={s}\n", .{
        offer.version,
        offer.name,
        offer.timing,
    });
    try ctx.stdout.print("origin  : {s} {s} {s} {s} {s} {s}\n", .{
        offer.origin.username,
        offer.origin.session_id,
        offer.origin.session_version,
        offer.origin.net_type,
        offer.origin.addr_type,
        offer.origin.address,
    });
    if (offer.connection) |connection| {
        try ctx.stdout.print("connect : {s} {s} {s}\n", .{
            connection.net_type,
            connection.addr_type,
            connection.address,
        });
    }
    if (offer.attribute("group")) |group| {
        try ctx.stdout.print("bundle  : {s}\n", .{group});
    }

    for (offer.media, 0..) |media, index| {
        try ctx.stdout.print("\nmedia {d} : {s} port {d}/{d} {s}, formats", .{
            index,
            media.kind,
            media.port,
            media.port_count,
            media.protocol,
        });
        for (media.formats) |format| try ctx.stdout.print(" {d}", .{format});
        try ctx.stdout.writeByte('\n');
        if (media.attribute("mid")) |mid| {
            try ctx.stdout.print("  mid    : {s}\n", .{mid});
        }
        for (media.formats) |format| {
            const codec = media.codec(format) orelse continue;
            if (codec.channels > 1) {
                try ctx.stdout.print("  codec  : {d} {s}/{d}/{d}", .{
                    format,
                    codec.name,
                    codec.clock_rate,
                    codec.channels,
                });
            } else {
                try ctx.stdout.print("  codec  : {d} {s}/{d}", .{
                    format,
                    codec.name,
                    codec.clock_rate,
                });
            }
            if (codec.fmtp) |fmtp| try ctx.stdout.print(" [{s}]", .{fmtp});
            try ctx.stdout.writeByte('\n');
        }
    }

    const capabilities = [_]sdp.Capability{
        .{
            .name = "opus",
            .clock_rate = 48000,
            .channels = 2,
            .fmtp = "minptime=10;useinbandfec=1",
        },
        .{ .name = "PCMU", .clock_rate = 8000 },
        .{
            .name = "H264",
            .clock_rate = 90000,
            .fmtp = "packetization-mode=1;profile-level-id=42e01f",
        },
    };

    const answer_text = sdp.buildAnswer(ctx.gpa, &offer, &capabilities, .{
        .address = address,
        .audio_port = audio_port,
        .video_port = video_port,
    }) catch |err| {
        try ctx.stdout.print("cannot build answer: {s}\n", .{@errorName(err)});
        return;
    };
    defer ctx.gpa.free(answer_text);

    try ctx.stdout.writeAll("\nanswer:\n");
    try ctx.stdout.writeAll(answer_text);

    var answer = sdp.parse(ctx.gpa, answer_text) catch |err| {
        try ctx.stdout.print("cannot parse our own answer: {s}\n", .{@errorName(err)});
        return;
    };
    defer answer.deinit(ctx.gpa);

    var negotiation = sdp.negotiate(ctx.gpa, &offer, &answer) catch |err| {
        try ctx.stdout.print("cannot negotiate: {s}\n", .{@errorName(err)});
        return;
    };
    defer negotiation.deinit(ctx.gpa);

    try ctx.stdout.writeAll("\nselected:\n");
    if (negotiation.media.len == 0) {
        try ctx.stdout.writeAll("  (no common media)\n");
    }
    for (negotiation.media) |media| {
        try ctx.stdout.print("  {s} on port {d}:", .{ media.kind, media.port });
        for (media.codecs) |codec| {
            try ctx.stdout.print(" {s}({d}->{d})", .{
                codec.name,
                codec.offer_payload,
                codec.answer_payload,
            });
        }
        try ctx.stdout.writeByte('\n');
    }

    if (out_path) |out| {
        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out, .data = answer_text }) catch |err| {
            try ctx.stdout.print("cannot write '{s}': {s}\n", .{ out, @errorName(err) });
            return;
        };
        try ctx.stdout.print("wrote  : {s}\n", .{out});
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Parse an SDP offer, build an answer and print the intersection.
        \\
        \\Usage:
        \\  rtc-zig run ch07/02_sdp [options]
        \\
        \\Options:
        \\  --file <path>       SDP offer (default: built-in two-media offer)
        \\  --address <ip>      Answer connection address (default: 127.0.0.1)
        \\  --audio-port <n>    Answer audio port (default: 5004)
        \\  --video-port <n>    Answer video port (default: 5006)
        \\  --out <path>        Write the generated answer
        \\
    );
}
