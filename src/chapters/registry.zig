//! Static registry of runnable lessons.
//!
//! Keeping every lesson behind one executable avoids a build graph with dozens
//! of artifacts while still giving each lesson its own file and test scope.

const std = @import("std");
const Context = @import("context.zig").Context;

pub const Lesson = struct {
    /// Stable command name, matching the upstream directory where possible.
    name: []const u8,
    title: []const u8,
    run: *const fn (Context) anyerror!void,
};

pub const all = [_]Lesson{
    .{
        .name = "ch01/00_hello_world",
        .title = "Hello, RTC",
        .run = @import("ch01/hello_world.zig").run,
    },
    .{
        .name = "ch01/01_buffer_viewer",
        .title = "Buffer viewer (hex/ASCII)",
        .run = @import("ch01/buffer_viewer.zig").run,
    },
    .{
        .name = "ch01/02_text_viewer",
        .title = "Text viewer (UTF-8)",
        .run = @import("ch01/text_viewer.zig").run,
    },
    .{
        .name = "ch01/03_hello_rtc_server",
        .title = "HelloRTC server",
        .run = @import("ch01/hello_rtc_server.zig").run,
    },
    .{
        .name = "ch01/04_hello_rtc_client",
        .title = "HelloRTC client",
        .run = @import("ch01/hello_rtc_client.zig").run,
    },
    .{
        .name = "ch02/01_bitmap_viewer",
        .title = "Bitmap viewer (BMP -> ASCII)",
        .run = @import("ch02/bitmap_viewer.zig").run,
    },
    .{
        .name = "ch02/02_capture_devices",
        .title = "Capture devices (enumerate/negotiate)",
        .run = @import("ch02/capture_devices.zig").run,
    },
    .{
        .name = "ch02/03_capture_frames",
        .title = "Capture frames (I420 -> PPM)",
        .run = @import("ch02/capture_frames.zig").run,
    },
    .{
        .name = "ch02/04_capture_queue",
        .title = "Capture pipeline (queue, drop, latency)",
        .run = @import("ch02/capture_queue.zig").run,
    },
    .{
        .name = "ch03/01_render_queue",
        .title = "Render queue (drop policy, pacing)",
        .run = @import("ch03/render_queue.zig").run,
    },
    .{
        .name = "ch03/04_avi_player",
        .title = "AVI player (container walk)",
        .run = @import("ch03/avi_player.zig").run,
    },
    .{
        .name = "ch03/05_avi_decode",
        .title = "AVI decode (H.264 -> I420)",
        .run = @import("ch03/avi_decode.zig").run,
    },
    .{
        .name = "ch03/06_avi_playback",
        .title = "AVI playback (decode -> queue -> render)",
        .run = @import("ch03/avi_playback.zig").run,
    },
    .{
        .name = "ch04/01_wav_info",
        .title = "WAV info (PCM, generated tone)",
        .run = @import("ch04/wav_info.zig").run,
    },
    .{
        .name = "ch04/02_audio_devices",
        .title = "Audio devices (capture/render)",
        .run = @import("ch04/audio_devices.zig").run,
    },
    .{
        .name = "ch04/03_audio_capture",
        .title = "Audio capture (WASAPI -> WAV)",
        .run = @import("ch04/audio_capture.zig").run,
    },
    .{
        .name = "ch04/04_agc_vad",
        .title = "AGC + VAD (synthetic signal)",
        .run = @import("ch04/agc_vad.zig").run,
    },
    .{
        .name = "ch04/05_aec_ans",
        .title = "AEC + ANS (synthetic echo and noise)",
        .run = @import("ch04/aec_ans.zig").run,
    },
    .{
        .name = "ch05/01_av_sync",
        .title = "A/V sync (audio master clock)",
        .run = @import("ch05/av_sync.zig").run,
    },
    .{
        .name = "ch05/02_audio_render",
        .title = "Audio render (WASAPI sine)",
        .run = @import("ch05/audio_render.zig").run,
    },
    .{
        .name = "ch05/03_mix_resample",
        .title = "Mix + resample (two tones -> WAV)",
        .run = @import("ch05/mix_resample.zig").run,
    },
    .{
        .name = "ch06/01_deflate",
        .title = "Deflate / zlib / gzip round trip",
        .run = @import("ch06/deflate.zig").run,
    },
    .{
        .name = "ch06/02_jpeg_viewer",
        .title = "JPEG viewer (baseline decode)",
        .run = @import("ch06/jpeg_viewer.zig").run,
    },
    .{
        .name = "ch06/03_mp4_info",
        .title = "MP4 info (boxes and sample table)",
        .run = @import("ch06/mp4_info.zig").run,
    },
    .{
        .name = "ch07/02_sdp",
        .title = "SDP parse, answer and negotiation",
        .run = @import("ch07/sdp.zig").run,
    },
    .{
        .name = "ch07/03_stun",
        .title = "STUN binding request/response",
        .run = @import("ch07/stun.zig").run,
    },
    .{
        .name = "ch07/04_rtp_rtcp",
        .title = "RTP packet and RTCP compound",
        .run = @import("ch07/rtp_rtcp.zig").run,
    },
    .{
        .name = "ch07/05_rtcp_feedback",
        .title = "RTCP feedback (NACK/PLI/FIR/REMB/TWCC)",
        .run = @import("ch07/rtcp_feedback.zig").run,
    },
    .{
        .name = "ch07/06_dtls",
        .title = "DTLS handshake (cookie, key block, Finished)",
        .run = @import("ch07/dtls.zig").run,
    },
    .{
        .name = "ch07/07_ice",
        .title = "ICE checklist and connectivity check",
        .run = @import("ch07/ice.zig").run,
    },
    .{
        .name = "ch07/08_turn",
        .title = "TURN allocation and ChannelData",
        .run = @import("ch07/turn.zig").run,
    },
    .{
        .name = "ch07/09_sctp",
        .title = "SCTP association and DataChannel",
        .run = @import("ch07/sctp.zig").run,
    },
    .{
        .name = "ch07/10_udp_link",
        .title = "Real UDP link (STUN, RTP, RTCP)",
        .run = @import("ch07/udp_link.zig").run,
    },
    .{
        .name = "ch07/11_dtls_link",
        .title = "DTLS over UDP (fragments, retransmission)",
        .run = @import("ch07/dtls_link.zig").run,
    },
    .{
        .name = "ch07/12_srtp",
        .title = "SRTP over UDP (DTLS key export)",
        .run = @import("ch07/srtp_link.zig").run,
    },
    .{
        .name = "ch07/13_srtcp",
        .title = "SRTCP, replay window and ROC",
        .run = @import("ch07/srtcp.zig").run,
    },
    .{
        .name = "ch07/14_srtp_gcm",
        .title = "SRTP/SRTCP with AES-GCM",
        .run = @import("ch07/srtp_gcm.zig").run,
    },
    .{
        .name = "ch07/15_dtls_auth",
        .title = "DTLS authentication (ECDSA SKE)",
        .run = @import("ch07/dtls_auth.zig").run,
    },
    .{
        .name = "ch07/16_dtls_cert",
        .title = "DTLS certificate chain (X.509)",
        .run = @import("ch07/dtls_cert.zig").run,
    },
    .{
        .name = "ch07/17_dtls_verify",
        .title = "DTLS CertificateVerify",
        .run = @import("ch07/dtls_verify.zig").run,
    },
    .{
        .name = "ch07/18_srtp_mki",
        .title = "SRTP MKI and key rotation",
        .run = @import("ch07/srtp_mki.zig").run,
    },
    .{
        .name = "ch07/19_dtls_chain",
        .title = "X.509 chain validation",
        .run = @import("ch07/dtls_chain.zig").run,
    },
    .{
        .name = "ch07/20_srtp_kdr",
        .title = "SRTP key derivation rate",
        .run = @import("ch07/srtp_kdr.zig").run,
    },
    .{
        .name = "ch07/21_ice_udp",
        .title = "ICE over UDP (role conflict, consent)",
        .run = @import("ch07/ice_udp.zig").run,
    },
    .{
        .name = "ch07/22_turn_relay",
        .title = "TURN relay server over UDP",
        .run = @import("ch07/turn_relay.zig").run,
    },
    .{
        .name = "ch07/23_sctp_runtime",
        .title = "SCTP congestion, reset and partial reliability",
        .run = @import("ch07/sctp_runtime.zig").run,
    },
    .{
        .name = "ch07/24_ice_restart",
        .title = "ICE restart (credentials, checklist reset)",
        .run = @import("ch07/ice_restart.zig").run,
    },
    .{
        .name = "ch07/25_ice_tcp",
        .title = "ICE-TCP (pairing, RFC 4571 framing)",
        .run = @import("ch07/ice_tcp.zig").run,
    },
    .{
        .name = "ch07/26_turn_auth",
        .title = "TURN auth, quotas and EVEN-PORT",
        .run = @import("ch07/turn_auth.zig").run,
    },
    .{
        .name = "ch07/27_turn_tcp",
        .title = "TURN over TCP (Connect, ConnectionBind)",
        .run = @import("ch07/turn_tcp.zig").run,
    },
    .{
        .name = "ch07/28_sctp_auth",
        .title = "SCTP AUTH (RFC 4895, key rotation)",
        .run = @import("ch07/sctp_auth.zig").run,
    },
    .{
        .name = "ch07/29_sctp_paths",
        .title = "SCTP heartbeats, failover and PMTU",
        .run = @import("ch07/sctp_paths.zig").run,
    },
    .{
        .name = "ch07/30_sctp_reconfig",
        .title = "SCTP add-streams and SSN reset",
        .run = @import("ch07/sctp_reconfig.zig").run,
    },
    .{
        .name = "ch07/31_crl_indirect",
        .title = "Indirect and delta CRLs",
        .run = @import("ch07/crl_indirect.zig").run,
    },
    .{
        .name = "ch07/32_turn_incoming",
        .title = "TURN incoming TCP peer runtime",
        .run = @import("ch07/turn_incoming.zig").run,
    },
    .{
        .name = "ch08/01_congestion",
        .title = "Congestion control (delay + loss)",
        .run = @import("ch08/congestion.zig").run,
    },
    .{
        .name = "ch08/02_jitter_buffer",
        .title = "Jitter buffer (fixed vs adaptive)",
        .run = @import("ch08/jitter_buffer.zig").run,
    },
    .{
        .name = "ch08/03_recovery",
        .title = "Error recovery (NACK vs FEC)",
        .run = @import("ch08/recovery.zig").run,
    },
    .{
        .name = "ch09/01_pipeline",
        .title = "Pipeline backpressure and drop policies",
        .run = @import("ch09/pipeline.zig").run,
    },
    .{
        .name = "ch09/02_topology",
        .title = "Mesh, SFU and MCU cost",
        .run = @import("ch09/topology.zig").run,
    },
    .{
        .name = "ch09/03_loopback",
        .title = "Multi-node loopback (real UDP)",
        .run = @import("ch09/loopback.zig").run,
    },
    .{
        .name = "ch10/01_metrics",
        .title = "Session metrics (success, stalls, bitrate)",
        .run = @import("ch10/metrics.zig").run,
    },
    .{
        .name = "ch10/02_quality",
        .title = "PSNR and SSIM on synthetic images",
        .run = @import("ch10/quality.zig").run,
    },
    .{
        .name = "ch10/03_quality_tools",
        .title = "Assets for VMAF and PESQ",
        .run = @import("ch10/quality_tools.zig").run,
    },
};

pub fn find(name: []const u8) ?Lesson {
    for (all) |lesson| {
        if (std.mem.eql(u8, lesson.name, name)) return lesson;
    }
    return null;
}

pub fn list(writer: *std.Io.Writer) !void {
    try writer.writeAll("Lessons:\n");
    for (all) |lesson| {
        try writer.print("  {s:<28} {s}\n", .{ lesson.name, lesson.title });
    }
}

test "lesson names are unique" {
    for (all, 0..) |lesson, i| {
        for (all[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, lesson.name, other.name));
        }
    }
}

test "find returns registered lessons" {
    const lesson = find("ch01/00_hello_world") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Hello, RTC", lesson.title);
    try std.testing.expect(find("nope") == null);
}
