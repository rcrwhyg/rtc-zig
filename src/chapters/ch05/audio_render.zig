//! Play a generated tone on the default (or chosen) render device.
//!
//! Provenance: toc-topic (5.2 platform audio rendering) + project-original.
//! The WASAPI backend is a project implementation, not a book source port.
//!
//! The callback fills one engine buffer at a time with a continuous sine. The
//! lesson reports how many buffers were delivered and how many callback gaps
//! were longer than two buffer durations (a rough underrun/glitch count).
//!
//!   rtc-zig run ch05/02_audio_render
//!   rtc-zig run ch05/02_audio_render -- --seconds 2 --freq 440 --amplitude 0.15

const std = @import("std");
const Context = @import("../context.zig").Context;
const args = @import("../args.zig");
const device = @import("../../audio/device.zig");
const render = @import("../../audio/render.zig");
const tone_mod = @import("../../audio/tone.zig");
const time = @import("../../common/time.zig");

const Tone = struct {
    source: tone_mod.StreamTone,

    fn fill(samples: []f32, info: render.Info, user: ?*anyopaque) void {
        _ = info;
        const self: *Tone = @ptrCast(@alignCast(user.?));
        self.source.fillF32(samples);
    }
};

pub fn run(ctx: Context) !void {
    const argv = ctx.args;
    if (args.flag(argv, "--help")) return writeUsage(ctx.stdout);

    const seconds = try args.u64Value(argv, "--seconds", 2);
    const block_ms = try args.u32Value(argv, "--block-ms", 10);
    const frequency = try args.u32Value(argv, "--freq", 440);
    const amplitude = blk: {
        const text = args.value(argv, "--amplitude") orelse break :blk 0.15;
        break :blk std.fmt.parseFloat(f64, text) catch {
            try ctx.stdout.print("--amplitude expects a number, got '{s}'\n", .{text});
            return;
        };
    };
    if (seconds == 0) {
        try ctx.stdout.writeAll("--seconds must be greater than zero\n");
        return;
    }
    if (amplitude < 0.0 or amplitude > 1.0) {
        try ctx.stdout.writeAll("--amplitude must be in 0..1\n");
        return;
    }

    const devices = device.enumerate(ctx.gpa, .render) catch |err| {
        try ctx.stdout.print("cannot enumerate render devices: {s}\n", .{@errorName(err)});
        try ctx.stdout.print("  {s}\n", .{device.lastError()});
        return;
    };
    defer device.freeDevices(ctx.gpa, devices);

    if (devices.len == 0) {
        try ctx.stdout.writeAll("no render devices found\n");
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
        selected = try device.defaultDevice(ctx.gpa, .render);
    }

    const target = selected orelse {
        try ctx.stdout.writeAll("no default render device\n");
        return;
    };

    var player = render.Render.open(ctx.gpa, target.id, .{ .block_ms = block_ms }) catch |err| {
        try ctx.stdout.print("cannot open '{s}': {s}\n", .{ target.name, @errorName(err) });
        try ctx.stdout.print("  {s}\n", .{render.lastError()});
        return;
    };
    defer player.deinit();

    const info = player.info();
    const buffer_ms = if (info.format.sample_rate > 0)
        info.buffer_frames * 1000 / info.format.sample_rate
    else
        0;

    try ctx.stdout.print("device  : {s}\n", .{target.name});
    try ctx.stdout.print(
        "format  : f32, {d} Hz, {d} ch, period {d} frames, buffer {d} frames ({d} ms)\n",
        .{
            info.format.sample_rate,
            info.format.channels,
            info.block_frames,
            info.buffer_frames,
            buffer_ms,
        },
    );
    try ctx.stdout.print("tone    : {d} Hz, amplitude {d:.2}, {d} s\n", .{ frequency, amplitude, seconds });
    try ctx.stdout.flush();

    var tone: Tone = .{
        .source = tone_mod.StreamTone.init(
            info.format.sample_rate,
            info.format.channels,
            @floatFromInt(frequency),
            amplitude,
        ),
    };

    var watch = time.Stopwatch.start(ctx.io);
    try player.start(Tone.fill, &tone);
    try time.sleepMilliseconds(ctx.io, @intCast(seconds * 1000));
    player.stop();
    const elapsed_ms = watch.elapsedMilliseconds(ctx.io);

    const blocks = player.blocks();
    const frames = player.frames();
    const rate: u64 = info.format.sample_rate;
    const expected_frames: u64 = seconds * rate;
    const played_ms: u64 = if (rate > 0) frames * 1000 / rate else 0;

    try ctx.stdout.print("\nblocks  : {d}\n", .{blocks});
    try ctx.stdout.print("frames  : {d} ({d}.{d:0>3} s, expected about {d})\n", .{
        frames,
        played_ms / 1000,
        played_ms % 1000,
        expected_frames,
    });
    try ctx.stdout.print("glitches: {d} (gap > 2 buffer durations)\n", .{player.glitches()});
    try ctx.stdout.print("elapsed : {d} ms\n", .{elapsed_ms});
    if (blocks == 0) {
        try ctx.stdout.writeAll("no buffers were delivered; check the output device and volume\n");
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Play a sine tone on a render device.
        \\
        \\Usage:
        \\  rtc-zig run ch05/02_audio_render [options]
        \\
        \\Options:
        \\  --device <index>   Render device index (default: system default)
        \\  --seconds <n>      Duration (default 2)
        \\  --block-ms <n>     Requested buffer duration (default 10)
        \\  --freq <hz>        Tone frequency (default 440)
        \\  --amplitude <0..1> Peak amplitude (default 0.15)
        \\
    );
}
