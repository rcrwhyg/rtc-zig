//! SDP parsing, serialization and Offer/Answer negotiation.
//!
//! Provenance: toc-topic (7.2.1 SDP format) + external-spec (RFC 4566) +
//! project-original. The model covers the fields an RTC offer/answer actually
//! uses: origin, connection, timing, session/media
//! attributes, `m=` lines, `rtpmap` and `fmtp`. Unknown `a=` attributes are
//! preserved. Numeric payload types are required; SCTP/`webrtc-datachannel`
//! media is not modelled yet.
//!
//! Parsed strings are **borrowed** from the input text: the caller must keep
//! the text alive for as long as the `Session` is used. Only the arrays are
//! allocated, and `Session.deinit` frees those arrays.

const std = @import("std");

pub const Error = error{
    InvalidLine,
    MissingVersion,
    MissingOrigin,
    MissingName,
    MissingTiming,
    InvalidOrigin,
    InvalidConnection,
    InvalidMedia,
    InvalidAttribute,
} || std.mem.Allocator.Error;

pub const Attribute = struct {
    name: []const u8,
    value: ?[]const u8 = null,
};

pub const Connection = struct {
    net_type: []const u8,
    addr_type: []const u8,
    address: []const u8,
};

pub const Origin = struct {
    username: []const u8,
    session_id: []const u8,
    session_version: []const u8,
    net_type: []const u8,
    addr_type: []const u8,
    address: []const u8,
};

pub const Codec = struct {
    payload: u32,
    name: []const u8,
    clock_rate: u32,
    channels: u16 = 1,
    fmtp: ?[]const u8 = null,
};

pub const Media = struct {
    kind: []const u8,
    port: u16,
    port_count: u16 = 1,
    protocol: []const u8,
    formats: []u32,
    connection: ?Connection = null,
    attributes: []Attribute,

    pub fn attribute(self: *const Media, name: []const u8) ?[]const u8 {
        for (self.attributes) |attr| {
            if (std.mem.eql(u8, attr.name, name)) return attr.value;
        }
        return null;
    }

    pub fn hasAttribute(self: *const Media, name: []const u8) bool {
        for (self.attributes) |attr| {
            if (std.mem.eql(u8, attr.name, name)) return true;
        }
        return false;
    }

    /// Looks up `a=rtpmap:<payload>` and, when present, `a=fmtp:<payload>`.
    /// Falls back to the RFC 3551 static payload types for common audio codecs.
    pub fn codec(self: *const Media, payload: u32) ?Codec {
        for (self.attributes) |attr| {
            if (!std.mem.eql(u8, attr.name, "rtpmap")) continue;
            const value = attr.value orelse continue;

            var tokens = std.mem.tokenizeAny(u8, value, " \t");
            const payload_text = tokens.next() orelse continue;
            const parsed_payload = std.fmt.parseInt(u32, payload_text, 10) catch continue;
            if (parsed_payload != payload) continue;

            const encoding = tokens.next() orelse continue;
            var parts = std.mem.splitScalar(u8, encoding, '/');
            const name = parts.next() orelse continue;
            const rate_text = parts.next() orelse continue;
            const rate = std.fmt.parseInt(u32, rate_text, 10) catch continue;
            const channels = if (parts.next()) |text|
                std.fmt.parseInt(u16, text, 10) catch 1
            else
                1;

            var fmtp: ?[]const u8 = null;
            for (self.attributes) |other| {
                if (!std.mem.eql(u8, other.name, "fmtp")) continue;
                const other_value = other.value orelse continue;
                var ft = std.mem.tokenizeAny(u8, other_value, " \t");
                const fmtp_payload_text = ft.next() orelse continue;
                const fmtp_payload = std.fmt.parseInt(u32, fmtp_payload_text, 10) catch continue;
                if (fmtp_payload != payload) continue;
                const space = std.mem.indexOfScalar(u8, other_value, ' ') orelse continue;
                fmtp = std.mem.trim(u8, other_value[space + 1 ..], " \t");
            }

            return .{
                .payload = payload,
                .name = name,
                .clock_rate = rate,
                .channels = channels,
                .fmtp = fmtp,
            };
        }

        return staticCodec(payload);
    }
};

pub const Session = struct {
    version: []const u8,
    origin: Origin,
    name: []const u8,
    connection: ?Connection,
    timing: []const u8,
    attributes: []Attribute,
    media: []Media,

    pub fn deinit(self: *Session, gpa: std.mem.Allocator) void {
        for (self.media) |media| {
            gpa.free(media.formats);
            gpa.free(media.attributes);
        }
        gpa.free(self.media);
        gpa.free(self.attributes);
        self.* = undefined;
    }

    pub fn attribute(self: *const Session, name: []const u8) ?[]const u8 {
        for (self.attributes) |attr| {
            if (std.mem.eql(u8, attr.name, name)) return attr.value;
        }
        return null;
    }

    /// Session-level `c=` is inherited by media sections that do not have one.
    pub fn connectionFor(self: *const Session, media: *const Media) ?Connection {
        return media.connection orelse self.connection;
    }
};

const MediaBuilder = struct {
    kind: []const u8,
    port: u16,
    port_count: u16 = 1,
    protocol: []const u8,
    formats: std.ArrayList(u32) = .empty,
    attributes: std.ArrayList(Attribute) = .empty,
    connection: ?Connection = null,

    fn deinit(self: *MediaBuilder, gpa: std.mem.Allocator) void {
        self.formats.deinit(gpa);
        self.attributes.deinit(gpa);
    }

    fn finish(self: *MediaBuilder, gpa: std.mem.Allocator) Error!Media {
        const formats = try self.formats.toOwnedSlice(gpa);
        errdefer gpa.free(formats);
        const attributes = try self.attributes.toOwnedSlice(gpa);
        return .{
            .kind = self.kind,
            .port = self.port,
            .port_count = self.port_count,
            .protocol = self.protocol,
            .formats = formats,
            .connection = self.connection,
            .attributes = attributes,
        };
    }
};

pub fn parse(gpa: std.mem.Allocator, text: []const u8) Error!Session {
    var session = Session{
        .version = "",
        .origin = .{
            .username = "",
            .session_id = "",
            .session_version = "",
            .net_type = "",
            .addr_type = "",
            .address = "",
        },
        .name = "",
        .connection = null,
        .timing = "",
        .attributes = &.{},
        .media = &.{},
    };

    var session_attributes: std.ArrayList(Attribute) = .empty;
    var media_list: std.ArrayList(Media) = .empty;
    var current: ?MediaBuilder = null;

    errdefer {
        for (media_list.items) |media| {
            gpa.free(media.formats);
            gpa.free(media.attributes);
        }
        media_list.deinit(gpa);
        session_attributes.deinit(gpa);
        if (current) |*builder| builder.deinit(gpa);
    }

    var saw_version = false;
    var saw_origin = false;
    var saw_name = false;
    var saw_timing = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0) continue;
        if (line.len < 2 or line[1] != '=') return error.InvalidLine;

        const kind = line[0];
        const value = std.mem.trim(u8, line[2..], " \r\t");

        switch (kind) {
            'v' => {
                session.version = value;
                saw_version = true;
            },
            'o' => {
                session.origin = try parseOrigin(value);
                saw_origin = true;
            },
            's' => {
                session.name = value;
                saw_name = true;
            },
            'c' => {
                const connection = try parseConnection(value);
                if (current) |*builder| {
                    builder.connection = connection;
                } else {
                    session.connection = connection;
                }
            },
            't' => {
                session.timing = value;
                saw_timing = true;
            },
            'a' => {
                const attr = try parseAttribute(value);
                if (current) |*builder| {
                    try builder.attributes.append(gpa, attr);
                } else {
                    try session_attributes.append(gpa, attr);
                }
            },
            'm' => {
                if (current) |*builder| {
                    try media_list.append(gpa, try builder.finish(gpa));
                }
                current = try parseMedia(gpa, value);
            },
            else => {},
        }
    }

    if (current) |*builder| {
        try media_list.append(gpa, try builder.finish(gpa));
    }

    if (!saw_version) return error.MissingVersion;
    if (!saw_origin) return error.MissingOrigin;
    if (!saw_name) return error.MissingName;
    if (!saw_timing) return error.MissingTiming;
    if (media_list.items.len == 0) return error.InvalidMedia;

    session.attributes = try session_attributes.toOwnedSlice(gpa);
    errdefer gpa.free(session.attributes);
    session.media = try media_list.toOwnedSlice(gpa);
    return session;
}

fn parseOrigin(value: []const u8) Error!Origin {
    var tokens = std.mem.tokenizeAny(u8, value, " \t");
    const username = tokens.next() orelse return error.InvalidOrigin;
    const session_id = tokens.next() orelse return error.InvalidOrigin;
    const session_version = tokens.next() orelse return error.InvalidOrigin;
    const net_type = tokens.next() orelse return error.InvalidOrigin;
    const addr_type = tokens.next() orelse return error.InvalidOrigin;
    const address = tokens.next() orelse return error.InvalidOrigin;
    return .{
        .username = username,
        .session_id = session_id,
        .session_version = session_version,
        .net_type = net_type,
        .addr_type = addr_type,
        .address = address,
    };
}

fn parseConnection(value: []const u8) Error!Connection {
    var tokens = std.mem.tokenizeAny(u8, value, " \t");
    const net_type = tokens.next() orelse return error.InvalidConnection;
    const addr_type = tokens.next() orelse return error.InvalidConnection;
    const address = tokens.next() orelse return error.InvalidConnection;
    return .{ .net_type = net_type, .addr_type = addr_type, .address = address };
}

fn parseAttribute(value: []const u8) Error!Attribute {
    if (value.len == 0) return error.InvalidAttribute;
    if (std.mem.indexOfScalar(u8, value, ':')) |colon| {
        return .{
            .name = std.mem.trim(u8, value[0..colon], " \t"),
            .value = std.mem.trim(u8, value[colon + 1 ..], " \t"),
        };
    }
    return .{ .name = value, .value = null };
}

fn parseMedia(gpa: std.mem.Allocator, value: []const u8) Error!MediaBuilder {
    var tokens = std.mem.tokenizeAny(u8, value, " \t");
    const kind = tokens.next() orelse return error.InvalidMedia;
    const port_text = tokens.next() orelse return error.InvalidMedia;
    const protocol = tokens.next() orelse return error.InvalidMedia;

    var port: u16 = 0;
    var port_count: u16 = 1;
    if (std.mem.indexOfScalar(u8, port_text, '/')) |slash| {
        port = std.fmt.parseInt(u16, port_text[0..slash], 10) catch return error.InvalidMedia;
        port_count = std.fmt.parseInt(u16, port_text[slash + 1 ..], 10) catch return error.InvalidMedia;
    } else {
        port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidMedia;
    }

    var builder = MediaBuilder{
        .kind = kind,
        .port = port,
        .port_count = port_count,
        .protocol = protocol,
    };
    errdefer builder.deinit(gpa);

    while (tokens.next()) |format_text| {
        const format = std.fmt.parseInt(u32, format_text, 10) catch return error.InvalidMedia;
        try builder.formats.append(gpa, format);
    }
    if (builder.formats.items.len == 0) return error.InvalidMedia;

    return builder;
}

fn staticCodec(payload: u32) ?Codec {
    const Static = struct { payload: u32, name: []const u8, rate: u32 };
    const table = [_]Static{
        .{ .payload = 0, .name = "PCMU", .rate = 8000 },
        .{ .payload = 8, .name = "PCMA", .rate = 8000 },
        .{ .payload = 9, .name = "G722", .rate = 8000 },
        .{ .payload = 18, .name = "G729", .rate = 8000 },
    };
    for (table) |entry| {
        if (entry.payload == payload) {
            return .{ .payload = payload, .name = entry.name, .clock_rate = entry.rate, .channels = 1 };
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Serialization
// ---------------------------------------------------------------------------

pub fn serialize(gpa: std.mem.Allocator, session: *const Session) ![]u8 {
    var output = try std.Io.Writer.Allocating.initCapacity(gpa, 4096);
    errdefer output.deinit();
    try writeSession(&output.writer, session);
    return output.toOwnedSlice();
}

fn writeSession(writer: *std.Io.Writer, session: *const Session) !void {
    try writer.print("v={s}\r\n", .{session.version});
    try writer.print("o={s} {s} {s} {s} {s} {s}\r\n", .{
        session.origin.username,
        session.origin.session_id,
        session.origin.session_version,
        session.origin.net_type,
        session.origin.addr_type,
        session.origin.address,
    });
    try writer.print("s={s}\r\n", .{session.name});
    if (session.connection) |connection| {
        try writer.print("c={s} {s} {s}\r\n", .{
            connection.net_type,
            connection.addr_type,
            connection.address,
        });
    }
    try writer.print("t={s}\r\n", .{session.timing});

    for (session.attributes) |attr| try writeAttribute(writer, attr);
    for (session.media) |media| {
        try writer.print("m={s} {d}", .{ media.kind, media.port });
        if (media.port_count > 1) try writer.print("/{d}", .{media.port_count});
        try writer.print(" {s}", .{media.protocol});
        for (media.formats) |format| try writer.print(" {d}", .{format});
        try writer.writeAll("\r\n");

        if (media.connection) |connection| {
            try writer.print("c={s} {s} {s}\r\n", .{
                connection.net_type,
                connection.addr_type,
                connection.address,
            });
        }
        for (media.attributes) |attr| try writeAttribute(writer, attr);
    }
}

fn writeAttribute(writer: *std.Io.Writer, attr: Attribute) !void {
    if (attr.value) |value| {
        try writer.print("a={s}:{s}\r\n", .{ attr.name, value });
    } else {
        try writer.print("a={s}\r\n", .{attr.name});
    }
}

// ---------------------------------------------------------------------------
// Offer / Answer
// ---------------------------------------------------------------------------

pub const SelectedCodec = struct {
    offer_payload: u32,
    answer_payload: u32,
    name: []const u8,
    clock_rate: u32,
    channels: u16,
};

pub const NegotiatedMedia = struct {
    kind: []const u8,
    port: u16,
    codecs: []SelectedCodec,
};

pub const Negotiation = struct {
    media: []NegotiatedMedia,

    pub fn deinit(self: *Negotiation, gpa: std.mem.Allocator) void {
        for (self.media) |media| gpa.free(media.codecs);
        gpa.free(self.media);
        self.* = undefined;
    }
};

/// Intersects an offer and an answer by media kind (in order) and codec
/// name/clock/channels. The answer's payload type is the one to send.
pub fn negotiate(gpa: std.mem.Allocator, offer: *const Session, answer: *const Session) Error!Negotiation {
    var result: std.ArrayList(NegotiatedMedia) = .empty;
    errdefer {
        for (result.items) |media| gpa.free(media.codecs);
        result.deinit(gpa);
    }

    var answer_index: usize = 0;
    for (offer.media) |offer_media| {
        while (answer_index < answer.media.len and
            !std.mem.eql(u8, answer.media[answer_index].kind, offer_media.kind))
        {
            answer_index += 1;
        }
        if (answer_index >= answer.media.len) continue;
        const answer_media = answer.media[answer_index];
        answer_index += 1;
        if (answer_media.port == 0) continue;

        var codecs: std.ArrayList(SelectedCodec) = .empty;
        errdefer codecs.deinit(gpa);

        for (offer_media.formats) |offer_payload| {
            const offer_codec = offer_media.codec(offer_payload) orelse continue;
            for (answer_media.formats) |answer_payload| {
                const answer_codec = answer_media.codec(answer_payload) orelse continue;
                if (!sameCodec(offer_codec, answer_codec)) continue;
                try codecs.append(gpa, .{
                    .offer_payload = offer_payload,
                    .answer_payload = answer_payload,
                    .name = answer_codec.name,
                    .clock_rate = answer_codec.clock_rate,
                    .channels = answer_codec.channels,
                });
                break;
            }
        }

        if (codecs.items.len == 0) {
            codecs.deinit(gpa);
            continue;
        }
        try result.append(gpa, .{
            .kind = offer_media.kind,
            .port = answer_media.port,
            .codecs = try codecs.toOwnedSlice(gpa),
        });
    }

    return .{ .media = try result.toOwnedSlice(gpa) };
}

fn sameCodec(a: Codec, b: Codec) bool {
    return std.ascii.eqlIgnoreCase(a.name, b.name) and
        a.clock_rate == b.clock_rate and
        a.channels == b.channels;
}

pub const Capability = struct {
    name: []const u8,
    clock_rate: u32,
    channels: u16 = 1,
    fmtp: ?[]const u8 = null,
};

pub const AnswerConfig = struct {
    address: []const u8 = "127.0.0.1",
    audio_port: u16 = 5004,
    video_port: u16 = 5006,
    session_id: []const u8 = "1",
    session_version: []const u8 = "1",
};

/// Builds a minimal answer from the offer and the local capabilities.
/// Unknown media are rejected with port 0 and no formats.
pub fn buildAnswer(
    gpa: std.mem.Allocator,
    offer: *const Session,
    capabilities: []const Capability,
    config: AnswerConfig,
) ![]u8 {
    var output = try std.Io.Writer.Allocating.initCapacity(gpa, 4096);
    errdefer output.deinit();
    const writer = &output.writer;

    try writer.writeAll("v=0\r\n");
    try writer.print("o=- {s} {s} IN IP4 {s}\r\n", .{
        config.session_id,
        config.session_version,
        config.address,
    });
    try writer.writeAll("s=-\r\n");
    try writer.print("c=IN IP4 {s}\r\n", .{config.address});
    try writer.writeAll("t=0 0\r\n");

    for (offer.media) |media| {
        const port = portFor(media.kind, config);
        var picked = false;

        // First decide whether anything matches, so a rejected media line can
        // use port 0 and format 0 as required by SDP.
        for (media.formats) |payload| {
            const codec = media.codec(payload) orelse continue;
            if (findCapability(capabilities, codec) != null) {
                picked = true;
                break;
            }
        }

        if (!picked) {
            try writer.print("m={s} 0 {s} 0\r\n", .{ media.kind, media.protocol });
            continue;
        }

        try writer.print("m={s} {d} {s}", .{ media.kind, port, media.protocol });
        for (media.formats) |payload| {
            const codec = media.codec(payload) orelse continue;
            if (findCapability(capabilities, codec) == null) continue;
            try writer.print(" {d}", .{payload});
        }
        try writer.writeAll("\r\n");

        for (media.formats) |payload| {
            const codec = media.codec(payload) orelse continue;
            const capability = findCapability(capabilities, codec) orelse continue;
            if (codec.channels > 1) {
                try writer.print("a=rtpmap:{d} {s}/{d}/{d}\r\n", .{
                    payload,
                    codec.name,
                    codec.clock_rate,
                    codec.channels,
                });
            } else {
                try writer.print("a=rtpmap:{d} {s}/{d}\r\n", .{
                    payload,
                    codec.name,
                    codec.clock_rate,
                });
            }
            if (capability.fmtp) |fmtp| {
                try writer.print("a=fmtp:{d} {s}\r\n", .{ payload, fmtp });
            }
        }

        try writer.writeAll("a=sendrecv\r\n");
        if (media.attribute("mid")) |mid| try writer.print("a=mid:{s}\r\n", .{mid});
        if (media.hasAttribute("rtcp-mux")) try writer.writeAll("a=rtcp-mux\r\n");
    }

    return output.toOwnedSlice();
}

fn portFor(kind: []const u8, config: AnswerConfig) u16 {
    if (std.mem.eql(u8, kind, "audio")) return config.audio_port;
    if (std.mem.eql(u8, kind, "video")) return config.video_port;
    return 9;
}

fn findCapability(capabilities: []const Capability, codec: Codec) ?*const Capability {
    for (capabilities) |*capability| {
        if (std.ascii.eqlIgnoreCase(capability.name, codec.name) and
            capability.clock_rate == codec.clock_rate and
            capability.channels == codec.channels)
        {
            return capability;
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const sample_offer =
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

test "parses an RTC offer" {
    const gpa = std.testing.allocator;
    var session = try parse(gpa, sample_offer);
    defer session.deinit(gpa);

    try std.testing.expectEqualStrings("0", session.version);
    try std.testing.expectEqualStrings("4611731400430051336", session.origin.session_id);
    try std.testing.expectEqualStrings("-", session.name);
    try std.testing.expectEqualStrings("0 0", session.timing);
    try std.testing.expectEqual(@as(usize, 1), session.attributes.len);
    try std.testing.expectEqualStrings("group", session.attributes[0].name);
    try std.testing.expectEqualStrings("BUNDLE 0 1", session.attributes[0].value.?);

    try std.testing.expectEqual(@as(usize, 2), session.media.len);
    const audio = session.media[0];
    try std.testing.expectEqualStrings("audio", audio.kind);
    try std.testing.expectEqual(@as(u16, 9), audio.port);
    try std.testing.expectEqualStrings("UDP/TLS/RTP/SAVPF", audio.protocol);
    try std.testing.expectEqualSlices(u32, &.{ 111, 0 }, audio.formats);

    const opus = audio.codec(111).?;
    try std.testing.expectEqualStrings("opus", opus.name);
    try std.testing.expectEqual(@as(u32, 48000), opus.clock_rate);
    try std.testing.expectEqual(@as(u16, 2), opus.channels);
    try std.testing.expectEqualStrings("minptime=10;useinbandfec=1", opus.fmtp.?);

    const pcmu = audio.codec(0).?;
    try std.testing.expectEqualStrings("PCMU", pcmu.name);
    try std.testing.expectEqual(@as(u32, 8000), pcmu.clock_rate);

    const video = session.media[1];
    const h264 = video.codec(96).?;
    try std.testing.expectEqualStrings("H264", h264.name);
    try std.testing.expectEqual(@as(u32, 90000), h264.clock_rate);
    try std.testing.expect(std.mem.indexOf(u8, h264.fmtp.?, "packetization-mode=1") != null);
    try std.testing.expectEqualStrings("VP8", video.codec(97).?.name);
}

test "builds an answer and negotiates it" {
    const gpa = std.testing.allocator;
    var offer = try parse(gpa, sample_offer);
    defer offer.deinit(gpa);

    const capabilities = [_]Capability{
        .{ .name = "opus", .clock_rate = 48000, .channels = 2, .fmtp = "minptime=10;useinbandfec=1" },
        .{ .name = "PCMU", .clock_rate = 8000 },
        .{ .name = "H264", .clock_rate = 90000, .fmtp = "packetization-mode=1;profile-level-id=42e01f" },
    };

    const answer_text = try buildAnswer(gpa, &offer, &capabilities, .{});
    defer gpa.free(answer_text);

    var answer = try parse(gpa, answer_text);
    defer answer.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), answer.media.len);
    try std.testing.expectEqual(@as(u16, 5004), answer.media[0].port);
    try std.testing.expectEqual(@as(u16, 5006), answer.media[1].port);
    try std.testing.expectEqualSlices(u32, &.{ 111, 0 }, answer.media[0].formats);
    try std.testing.expectEqualSlices(u32, &.{96}, answer.media[1].formats);
    try std.testing.expectEqualStrings("opus", answer.media[0].codec(111).?.name);
    try std.testing.expectEqualStrings("H264", answer.media[1].codec(96).?.name);
    try std.testing.expectEqualStrings("0", answer.media[0].attribute("mid").?);
    try std.testing.expect(answer.media[0].hasAttribute("rtcp-mux"));

    var negotiation = try negotiate(gpa, &offer, &answer);
    defer negotiation.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), negotiation.media.len);
    try std.testing.expectEqual(@as(usize, 2), negotiation.media[0].codecs.len);
    try std.testing.expectEqual(@as(usize, 1), negotiation.media[1].codecs.len);
    try std.testing.expectEqualStrings("opus", negotiation.media[0].codecs[0].name);
    try std.testing.expectEqualStrings("H264", negotiation.media[1].codecs[0].name);
}

test "rejects media without a common capability" {
    const gpa = std.testing.allocator;
    var offer = try parse(gpa, sample_offer);
    defer offer.deinit(gpa);

    const capabilities = [_]Capability{
        .{ .name = "VP9", .clock_rate = 90000 },
    };
    const answer_text = try buildAnswer(gpa, &offer, &capabilities, .{});
    defer gpa.free(answer_text);

    var answer = try parse(gpa, answer_text);
    defer answer.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 0), answer.media[0].port);
    try std.testing.expectEqualSlices(u32, &.{0}, answer.media[0].formats);

    var negotiation = try negotiate(gpa, &offer, &answer);
    defer negotiation.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), negotiation.media.len);
}

test "serialize round trips the parsed session" {
    const gpa = std.testing.allocator;
    var session = try parse(gpa, sample_offer);
    defer session.deinit(gpa);

    const text = try serialize(gpa, &session);
    defer gpa.free(text);

    var reparsed = try parse(gpa, text);
    defer reparsed.deinit(gpa);

    try std.testing.expectEqual(session.media.len, reparsed.media.len);
    try std.testing.expectEqualStrings(session.origin.session_id, reparsed.origin.session_id);
    try std.testing.expectEqualStrings(
        session.media[0].codec(111).?.fmtp.?,
        reparsed.media[0].codec(111).?.fmtp.?,
    );
}

test "malformed and incomplete input is rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidLine, parse(gpa, "not sdp"));
    try std.testing.expectError(error.MissingVersion, parse(gpa, "o=- 1 1 IN IP4 127.0.0.1\ns=-\nt=0 0\nm=audio 9 RTP/AVP 0\n"));
    try std.testing.expectError(error.InvalidMedia, parse(gpa, "v=0\no=- 1 1 IN IP4 127.0.0.1\ns=-\nt=0 0\n"));
}
