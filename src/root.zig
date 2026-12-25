//! Public library root for the Zig port of rtcbook.
//!
//! Layout mirrors the reference project, but modules are grouped by domain
//! rather than by C++ class:
//!
//!   common/    types, byte buffers, networking, timers, queues
//!   protocol/  wire formats shared by lessons
//!   chapters/  runnable lessons, one file per upstream sample
//!   video/     frame formats, I420, colour, capture and render queue
//!   audio/     PCM, WAV, DSP, AEC/ANS, capture and render backends
//!   rtc/       signalling, NAT traversal, security, transport and metrics

const std = @import("std");

pub const common = struct {
    pub const types = @import("common/types.zig");
    pub const bytes = @import("common/bytes.zig");
    pub const file = @import("common/file.zig");
    pub const hex = @import("common/hex.zig");
    pub const utf8 = @import("common/utf8.zig");
    pub const time = @import("common/time.zig");
    pub const msg_queue = @import("common/msg_queue.zig");
    pub const net = @import("common/net.zig");
};

pub const protocol = struct {
    pub const hello = @import("protocol/hello.zig");
    pub const hello_server = @import("protocol/hello_server.zig");
    pub const hello_client = @import("protocol/hello_client.zig");
};

pub const bmp = @import("file/bmp.zig");
pub const avi = @import("file/avi.zig");
pub const jpeg = @import("file/jpeg.zig");
pub const mp4 = @import("file/mp4.zig");

pub const audio = struct {
    pub const format = @import("audio/format.zig");
    pub const frame = @import("audio/frame.zig");
    pub const wav = @import("audio/wav.zig");
    pub const tone = @import("audio/tone.zig");
    pub const resample = @import("audio/resample.zig");
    pub const mixer = @import("audio/mixer.zig");
    pub const preprocess = @import("audio/preprocess.zig");
    pub const aec = @import("audio/aec.zig");
    pub const ans = @import("audio/ans.zig");
    pub const fft = @import("audio/fft.zig");
    pub const io_types = @import("audio/io_types.zig");
    pub const device = @import("audio/device.zig");
    pub const capture = @import("audio/capture.zig");
    pub const render = @import("audio/render.zig");
};

pub const video = struct {
    pub const format = @import("video/format.zig");
    pub const frame = @import("video/frame.zig");
    pub const color = @import("video/color.zig");
    pub const convert = @import("video/convert.zig");
    pub const capture = @import("video/capture.zig");
    pub const ppm = @import("video/ppm.zig");
    pub const render_queue = @import("video/render_queue.zig");
    /// The I420 module. Exported as `yuv420` because `i420` is a primitive
    /// integer type name in Zig (420-bit signed).
    pub const yuv420 = @import("video/i420.zig");
};

pub const av = struct {
    pub const sync = @import("av/sync.zig");
};

pub const rtc = struct {
    pub const sdp = @import("rtc/sdp.zig");
    pub const stun = @import("rtc/stun.zig");
    pub const rtp = @import("rtc/rtp.zig");
    pub const rtcp = @import("rtc/rtcp.zig");
    pub const rtcp_fb = @import("rtc/rtcp_fb.zig");
    pub const dtls = @import("rtc/dtls.zig");
    pub const srtp = @import("rtc/srtp.zig");
    pub const x509 = @import("rtc/x509.zig");
    pub const tls_server = @import("rtc/tls_server.zig");
    pub const ice = @import("rtc/ice.zig");
    pub const turn = @import("rtc/turn.zig");
    pub const turn_server = @import("rtc/turn_server.zig");
    pub const sctp = @import("rtc/sctp.zig");
    pub const sctp_runtime = @import("rtc/sctp_runtime.zig");
    pub const congestion = @import("rtc/congestion.zig");
    pub const pacer = @import("rtc/pacer.zig");
    pub const jitter_buffer = @import("rtc/jitter_buffer.zig");
    pub const recovery = @import("rtc/recovery.zig");
    pub const pipeline = @import("rtc/pipeline.zig");
    pub const metrics = @import("rtc/metrics.zig");
};

pub const chapters = struct {
    pub const context = @import("chapters/context.zig");
    pub const registry = @import("chapters/registry.zig");
};

pub const codec = struct {
    pub const deflate = @import("codec/deflate.zig");
    pub const h264 = @import("codec/h264.zig");
    pub const openh264_binary = @import("codec/openh264_binary.zig");
};

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(common.types);
    std.testing.refAllDecls(common.bytes);
    std.testing.refAllDecls(common.file);
    std.testing.refAllDecls(common.hex);
    std.testing.refAllDecls(common.utf8);
    std.testing.refAllDecls(common.time);
    std.testing.refAllDecls(common.msg_queue);
    std.testing.refAllDecls(common.net);
    std.testing.refAllDecls(protocol.hello);
    std.testing.refAllDecls(protocol.hello_server);
    std.testing.refAllDecls(protocol.hello_client);
    std.testing.refAllDecls(bmp);
    std.testing.refAllDecls(avi);
    std.testing.refAllDecls(jpeg);
    std.testing.refAllDecls(mp4);
    std.testing.refAllDecls(audio.format);
    std.testing.refAllDecls(audio.frame);
    std.testing.refAllDecls(audio.wav);
    std.testing.refAllDecls(audio.tone);
    std.testing.refAllDecls(audio.resample);
    std.testing.refAllDecls(audio.mixer);
    std.testing.refAllDecls(audio.preprocess);
    std.testing.refAllDecls(audio.aec);
    std.testing.refAllDecls(audio.ans);
    std.testing.refAllDecls(audio.fft);
    std.testing.refAllDecls(audio.device);
    std.testing.refAllDecls(audio.capture);
    std.testing.refAllDecls(audio.render);
    std.testing.refAllDecls(av.sync);
    std.testing.refAllDecls(rtc.sdp);
    std.testing.refAllDecls(rtc.stun);
    std.testing.refAllDecls(rtc.rtp);
    std.testing.refAllDecls(rtc.rtcp);
    std.testing.refAllDecls(rtc.rtcp_fb);
    std.testing.refAllDecls(rtc.dtls);
    std.testing.refAllDecls(rtc.srtp);
    std.testing.refAllDecls(rtc.x509);
    std.testing.refAllDecls(rtc.tls_server);
    std.testing.refAllDecls(rtc.ice);
    std.testing.refAllDecls(rtc.turn);
    std.testing.refAllDecls(rtc.turn_server);
    std.testing.refAllDecls(rtc.sctp);
    std.testing.refAllDecls(rtc.sctp_runtime);
    std.testing.refAllDecls(rtc.congestion);
    std.testing.refAllDecls(rtc.pacer);
    std.testing.refAllDecls(rtc.jitter_buffer);
    std.testing.refAllDecls(rtc.recovery);
    std.testing.refAllDecls(rtc.pipeline);
    std.testing.refAllDecls(rtc.metrics);
    std.testing.refAllDecls(video.format);
    std.testing.refAllDecls(video.frame);
    std.testing.refAllDecls(video.color);
    std.testing.refAllDecls(video.convert);
    std.testing.refAllDecls(video.capture);
    std.testing.refAllDecls(video.ppm);
    std.testing.refAllDecls(video.render_queue);
    std.testing.refAllDecls(video.yuv420);
    std.testing.refAllDecls(codec.deflate);
    std.testing.refAllDecls(codec.h264);
    std.testing.refAllDecls(codec.openh264_binary);
    std.testing.refAllDecls(chapters.registry);
}
