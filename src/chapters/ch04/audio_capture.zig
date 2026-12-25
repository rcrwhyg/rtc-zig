//! Record from the default (or chosen) capture device.
//!
//! Provenance: toc-topic (4.3 platform audio capture) + project-original
//! WASAPI implementation. The upstream ch04 samples only enumerate devices.
//!
//! WASAPI shared mode gives float32 at the system mix rate. The callback only
//! appends to a buffer; after stopping we write one WAV and report peak/RMS,
//! block count and the device timestamp span. No resampling is done here.
//!
//!   rtc-zig run ch04/03_audio_capture -- --seconds 3 --out capture.wav
//!   rtc-zig run ch04/03_audio_capture -- --device 1 --seconds 2

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const audio = @import("../../audio/format.zig");
const wav = @import("../../audio/wav.zig");
const device = @import("../../audio/device.zig");
const capture = @import("../../audio/capture.zig");
const time = @import("../../common/time.zig");

const Sink = struct {
    gpa: std.mem.Allocator,
    samples: std.ArrayList(f32) = .empty,
    error_name: ?[]const u8 = null,
    first_qpc: u64 = 0,
    last_qpc: u64 = 0,
    blocks: usize = 0,

    fn onSamples(data: []const f32, info: capture.Info, qpc_100ns: u64, user: ?*anyopaque) void {
        _ = info;
        const self: *Sink = @ptrCast(@alignCast(user.?));
        if (self.first_qpc == 0) self.first_qpc = qpc_100ns;
        self.last_qpc = qpc_100ns;
        self.blocks += 1;
        self.samples.appendSlice(self.gpa, data) catch |err| {
            self.error_name = @errorName(err);
        };
    }
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const seconds = try args.u64Value(argv, "--seconds", 3);
    const block_ms = try args.u32Value(argv, "--block-ms", 10);
    const out_path = args.value(argv, "--out") orelse "capture.wav";
    if (seconds == 0) {
        try ctx.stdout.writeAll("--seconds must be greater than zero\n");
        return;
    }

    const devices = device.enumerate(ctx.gpa, .capture) catch |err| {
        try ctx.stdout.print("cannot enumerate capture devices: {s}\n", .{@errorName(err)});
        try ctx.stdout.print("  {s}\n", .{device.lastError()});
        return;
    };
    defer device.freeDevices(ctx.gpa, devices);

    if (devices.len == 0) {
        try ctx.stdout.writeAll("no capture devices found\n");
        return;
    }

    var selected: ?device.DeviceInfo = null;
    defer if (selected) |*info| info.deinit(ctx.gpa);

    if (args.value(argv, "--device")) |text| {
        const index = std.fmt.parseInt(usize, text, 10) catch {
            try ctx.stdout.print("--device expects an index, got '{s}'\n", .{text});
            return;
        };
        if (index >= devices.len) {
            try ctx.stdout.print("device {d} does not exist (found {d})\n", .{ index, devices.len });
            return;
        }
        selected = .{
            .id = try ctx.gpa.dupe(u8, devices[index].id),
            .name = try ctx.gpa.dupe(u8, devices[index].name),
        };
    } else {
        selected = try device.defaultDevice(ctx.gpa, .capture);
    }

    const target = selected orelse {
        try ctx.stdout.writeAll("no default capture device\n");
        return;
    };

    var recorder = capture.Capture.open(ctx.gpa, target.id, .{ .block_ms = block_ms }) catch |err| {
        try ctx.stdout.print("cannot open '{s}': {s}\n", .{ target.name, @errorName(err) });
        try ctx.stdout.print("  {s}\n", .{capture.lastError()});
        return;
    };
    defer recorder.deinit();

    const info = recorder.info();
    try ctx.stdout.print("device  : {s}\n", .{target.name});
    try ctx.stdout.print(
        "format  : f32, {d} Hz, {d} ch ({d} frames/block)\n",
        .{ info.format.sample_rate, info.format.channels, info.block_frames },
    );
    try ctx.stdout.print("record  : {d} s, block {d} ms\n", .{ seconds, block_ms });
    try ctx.stdout.flush();

    var sink: Sink = .{ .gpa = ctx.gpa };
    defer sink.samples.deinit(ctx.gpa);

    try recorder.start(Sink.onSamples, &sink);
    try time.sleepMilliseconds(ctx.io, @intCast(seconds * 1000));
    recorder.stop();

    if (sink.error_name) |name| {
        try ctx.stdout.print("\nrecording stopped early: {s}\n", .{name});
    }

    const channels: usize = info.format.channels;
    const rate: usize = info.format.sample_rate;
    const frames = sink.samples.items.len / channels;
    const expected_blocks: u64 = if (info.block_frames > 0)
        seconds * @as(u64, rate) / @as(u64, info.block_frames)
    else
        0;

    try ctx.stdout.print("\nframes  : {d} ({d}.{d:0>3} s)\n", .{
        frames,
        frames / rate,
        (frames % rate) * 1000 / rate,
    });
    try ctx.stdout.print("blocks  : {d} (expected about {d})\n", .{ sink.blocks, expected_blocks });
    if (sink.first_qpc != 0 and sink.last_qpc > sink.first_qpc) {
        const span_100ns = sink.last_qpc - sink.first_qpc;
        try ctx.stdout.print("qpc span: {d}.{d:0>3} s (device timestamps)\n", .{
            span_100ns / 10_000_000,
            (span_100ns % 10_000_000) / 10_000,
        });
    }

    const stats = analyze(sink.samples.items);
    try ctx.stdout.print("peak    : {d:.3} ({d:.1} dBFS)\n", .{ stats.peak, toDb(stats.peak) });
    try ctx.stdout.print("rms     : {d:.3} ({d:.1} dBFS)\n", .{ stats.rms, toDb(stats.rms) });

    if (frames > 0) {
        const pcm = std.mem.sliceAsBytes(sink.samples.items);
        const encoded = wav.encodePcm(ctx.gpa, info.format, pcm) catch |err| {
            try ctx.stdout.print("cannot encode WAV: {s}\n", .{@errorName(err)});
            return;
        };
        defer ctx.gpa.free(encoded);
        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out_path, .data = encoded }) catch |err| {
            try ctx.stdout.print("cannot write '{s}': {s}\n", .{ out_path, @errorName(err) });
            return;
        };
        try ctx.stdout.print("wrote   : {s} ({d} bytes)\n", .{ out_path, encoded.len });
    } else {
        try ctx.stdout.writeAll("no samples arrived; check the microphone privacy setting\n");
    }
}

const Stats = struct { peak: f64, rms: f64 };

fn analyze(samples: []const f32) Stats {
    var peak: f64 = 0.0;
    var sum: f64 = 0.0;
    for (samples) |sample| {
        const value: f64 = sample;
        peak = @max(peak, @abs(value));
        sum += value * value;
    }
    return .{
        .peak = peak,
        .rms = if (samples.len == 0) 0.0 else @sqrt(sum / @as(f64, @floatFromInt(samples.len))),
    };
}

fn toDb(value: f64) f64 {
    if (value <= 0.0) return -std.math.inf(f64);
    return 20.0 * @log10(value);
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Record from a capture device to a float32 WAV.
        \\
        \\Usage:
        \\  rtc-zig run ch04/03_audio_capture [options]
        \\
        \\Options:
        \\  --device <index>  Capture device index (default: system default)
        \\  --seconds <n>     Duration (default 3)
        \\  --block-ms <n>    Requested buffer duration (default 10)
        \\  --out <path>      Output WAV (default capture.wav)
        \\
    );
}
