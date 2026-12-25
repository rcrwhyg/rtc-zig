//! Media Foundation capture backend (Windows).
//!
//! Upstream (`Common/COMBridge/WinDSVideoCapture.*`) uses DirectShow with a
//! custom sink filter. This backend uses Media Foundation's Source Reader
//! instead: fewer COM objects, no graph building, and the driver can be asked
//! to convert to RGB32 when the native format is MJPG. The observable
//! contract is the same: enumerate devices, pick a format, receive frames on a
//! worker thread.
//!
//! Zig 0.17 removed `@cImport`. The C surface lives in `mf_c.h` and is
//! translated by `build.zig` into the `mf_c` module.
//!
//! Only I420 frames are produced. The Source Reader negotiates RGB32 (BGRA in
//! memory) or YUY2 and converts here.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("mf_c");
const types = @import("../capture_types.zig");
const format = @import("../format.zig");
const convert = @import("../convert.zig");
const Frame = @import("../frame.zig").Frame;

comptime {
    if (builtin.os.tag != .windows) @compileError("windows_mf.zig is Windows-only");
}

pub const Error = error{
    MediaFoundation,
    NoDevice,
    UnsupportedFormat,
    AlreadyStarted,
};

const stream_index: c.DWORD = @intCast(c.MF_SOURCE_READER_FIRST_VIDEO_STREAM);

// Media Foundation attribute GUIDs. The translated header exposes several of
// these as `extern const`, which would require linking `mfuuid`; defining the
// handful used here keeps the link line to mfplat + mfreadwrite.
fn guid(data1: u32, data2: u16, data3: u16, tail: [8]u8) c.GUID {
    return .{ .Data1 = data1, .Data2 = data2, .Data3 = data3, .Data4 = tail };
}

const mf_base_tail = [8]u8{ 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71 };
const media_type_video = guid(0x73646976, 0x0000, 0x0010, mf_base_tail); // 'vids'
const video_format_rgb32 = guid(0x00000016, 0x0000, 0x0010, mf_base_tail);
const video_format_yuy2 = guid(0x32595559, 0x0000, 0x0010, mf_base_tail);
const mt_major_type = guid(0x48EBA18E, 0xF8C9, 0x4687, .{ 0xBF, 0x11, 0x0A, 0x74, 0xC9, 0xF9, 0x6A, 0x8F });
const mt_subtype = guid(0xF7E34C9A, 0x42E8, 0x4714, .{ 0xB7, 0x4B, 0xCB, 0x29, 0xD7, 0x2C, 0x35, 0xE5 });
const mt_frame_size = guid(0x1652C33D, 0xD6B2, 0x4012, .{ 0xB8, 0x34, 0x72, 0x03, 0x08, 0x49, 0xA3, 0x7D });
const mt_frame_rate = guid(0xC459A2E8, 0x3D2C, 0x4E44, .{ 0xB1, 0x32, 0xFE, 0xE5, 0x15, 0x6C, 0x7B, 0xB0 });
const mt_default_stride = guid(0x644B4E48, 0x1E02, 0x4516, .{ 0xB0, 0xEB, 0xC0, 0x1C, 0xA9, 0xD4, 0x9A, 0xC6 });

fn check(hr: c.HRESULT) Error!void {
    if (hr < 0) {
        std.log.err("Media Foundation: HRESULT=0x{x}", .{@as(u32, @bitCast(hr))});
        return error.MediaFoundation;
    }
}

fn release(obj: anytype) void {
    _ = obj.lpVtbl.*.Release.?(obj);
}

fn guidEqual(a: c.GUID, b: c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

fn packU64(high: u32, low: u32) u64 {
    return (@as(u64, high) << 32) | low;
}

fn allocDeviceString(obj: *c.IMFActivate, key: *const c.GUID, gpa: std.mem.Allocator) ![]u8 {
    var wide: c.LPWSTR = null;
    var length: c.UINT32 = 0;
    try check(obj.lpVtbl.*.GetAllocatedString.?(obj, key, &wide, &length));
    defer c.CoTaskMemFree(@ptrCast(wide));
    return std.unicode.utf16LeToUtf8Alloc(gpa, wide[0..length]);
}

fn createDeviceAttributes() !*c.IMFAttributes {
    var attributes: ?*c.IMFAttributes = null;
    try check(c.MFCreateAttributes(&attributes, 1));
    errdefer release(attributes.?);
    try check(attributes.?.lpVtbl.*.SetGUID.?(
        attributes.?,
        &c.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE,
        &c.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID,
    ));
    return attributes.?;
}

/// Returns every video capture device. The caller owns the strings.
pub fn enumerate(gpa: std.mem.Allocator) ![]types.DeviceInfo {
    try check(c.MFStartup(@intCast(c.MF_VERSION), 0));
    defer _ = c.MFShutdown();

    const attributes = try createDeviceAttributes();
    defer release(attributes);

    var activates: [*c][*c]c.IMFActivate = null;
    var count: c.UINT32 = 0;
    try check(c.MFEnumDeviceSources(attributes, &activates, &count));
    defer c.CoTaskMemFree(@ptrCast(activates));

    var list: std.ArrayList(types.DeviceInfo) = .empty;
    errdefer {
        for (list.items) |*device| device.deinit(gpa);
        list.deinit(gpa);
    }

    var index: usize = 0;
    while (index < count) : (index += 1) {
        const activate: *c.IMFActivate = activates[index];
        defer release(activate);

        const name = allocDeviceString(activate, &c.MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, gpa) catch |err| {
            std.log.warn("capture: device {d} has no friendly name ({s})", .{ index, @errorName(err) });
            continue;
        };
        errdefer gpa.free(name);

        const id = allocDeviceString(
            activate,
            &c.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK,
            gpa,
        ) catch |err| {
            std.log.warn("capture: device {d} has no symbolic link ({s})", .{ index, @errorName(err) });
            gpa.free(name);
            continue;
        };

        try list.append(gpa, .{ .id = id, .name = name });
    }

    return list.toOwnedSlice(gpa);
}

fn findActivation(gpa: std.mem.Allocator, device_id: []const u8) !*c.IMFActivate {
    const attributes = try createDeviceAttributes();
    defer release(attributes);

    var activates: [*c][*c]c.IMFActivate = null;
    var count: c.UINT32 = 0;
    try check(c.MFEnumDeviceSources(attributes, &activates, &count));
    defer c.CoTaskMemFree(@ptrCast(activates));

    var found: ?*c.IMFActivate = null;
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const activate: *c.IMFActivate = activates[index];
        if (found == null) {
            const id = allocDeviceString(
                activate,
                &c.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK,
                gpa,
            ) catch null;
            if (id) |value| {
                defer gpa.free(value);
                if (std.mem.eql(u8, value, device_id)) {
                    found = activate;
                    continue;
                }
            }
        }
        release(activate);
    }
    return found orelse error.NoDevice;
}

fn trySetType(reader: *c.IMFSourceReader, width: u32, height: u32, fps: u32, subtype: *const c.GUID) bool {
    var media_type: ?*c.IMFMediaType = null;
    if (c.MFCreateMediaType(&media_type) < 0) return false;
    defer release(media_type.?);

    const attr: *c.IMFMediaTypeVtbl = media_type.?.lpVtbl;
    _ = attr.SetGUID.?(media_type.?, &mt_major_type, &media_type_video);
    _ = attr.SetGUID.?(media_type.?, &mt_subtype, subtype);
    if (width != 0 and height != 0) {
        _ = attr.SetUINT64.?(media_type.?, &mt_frame_size, packU64(width, height));
    }
    if (fps != 0) {
        _ = attr.SetUINT64.?(media_type.?, &mt_frame_rate, packU64(fps, 1));
    }

    return reader.lpVtbl.*.SetCurrentMediaType.?(reader, stream_index, null, media_type.?) >= 0;
}

pub const Capture = struct {
    gpa: std.mem.Allocator,
    source: *c.IMFMediaSource,
    reader: *c.IMFSourceReader,
    info: types.Info,
    stride: usize,
    bottom_up: bool,
    running: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    handler: ?types.FrameHandler = null,
    user: ?*anyopaque = null,
    released: bool = false,

    pub fn open(gpa: std.mem.Allocator, device_id: []const u8, config: types.Config) !Capture {
        if (config.output_format != .i420) return error.UnsupportedFormat;

        try check(c.MFStartup(@intCast(c.MF_VERSION), 0));
        errdefer _ = c.MFShutdown();

        const activation = try findActivation(gpa, device_id);
        defer release(activation);

        var source: ?*c.IMFMediaSource = null;
        try check(c.MFCreateDeviceSource(@ptrCast(activation), &source));
        errdefer release(source.?);

        var reader_attributes: ?*c.IMFAttributes = null;
        try check(c.MFCreateAttributes(&reader_attributes, 1));
        defer release(reader_attributes.?);
        _ = reader_attributes.?.lpVtbl.*.SetUINT32.?(
            reader_attributes.?,
            &c.MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING,
            1,
        );

        var reader: ?*c.IMFSourceReader = null;
        try check(c.MFCreateSourceReaderFromMediaSource(source.?, reader_attributes.?, &reader));
        errdefer release(reader.?);

        const reader_vtbl: *c.IMFSourceReaderVtbl = reader.?.lpVtbl;
        try check(reader_vtbl.SetStreamSelection.?(reader.?, @intCast(c.MF_SOURCE_READER_ALL_STREAMS), 0));
        try check(reader_vtbl.SetStreamSelection.?(reader.?, stream_index, 1));

        // Prefer the requested size, then let the driver pick, then fall back
        // to YUY2, then to the native type. Video processing is enabled above,
        // so RGB32 can be produced from MJPG-only devices.
        var chosen =
            trySetType(reader.?, config.width, config.height, config.fps, &video_format_rgb32) or
            trySetType(reader.?, 0, 0, 0, &video_format_rgb32) or
            trySetType(reader.?, config.width, config.height, config.fps, &video_format_yuy2) or
            trySetType(reader.?, 0, 0, 0, &video_format_yuy2);

        if (!chosen) {
            // A null media type asks for the current native type.
            chosen = reader_vtbl.SetCurrentMediaType.?(reader.?, stream_index, null, null) >= 0;
        }
        if (!chosen) return error.UnsupportedFormat;

        var actual: ?*c.IMFMediaType = null;
        try check(reader_vtbl.GetCurrentMediaType.?(reader.?, stream_index, &actual));
        defer release(actual.?);
        const actual_vtbl: *c.IMFMediaTypeVtbl = actual.?.lpVtbl;

        var subtype: c.GUID = undefined;
        _ = actual_vtbl.GetGUID.?(actual.?, &mt_subtype, &subtype);
        const source_format: format.PixelFormat = if (guidEqual(subtype, video_format_rgb32))
            .bgra
        else if (guidEqual(subtype, video_format_yuy2))
            .yuy2
        else
            return error.UnsupportedFormat;

        var size: c.UINT64 = 0;
        _ = actual_vtbl.GetUINT64.?(actual.?, &mt_frame_size, &size);
        const width: u32 = @intCast(size >> 32);
        const height: u32 = @intCast(size & 0xFFFF_FFFF);
        if (width == 0 or height == 0) return error.UnsupportedFormat;

        var rate: c.UINT64 = 0;
        _ = actual_vtbl.GetUINT64.?(actual.?, &mt_frame_rate, &rate);
        const fps: u32 = if (rate == 0) 0 else @intCast(rate >> 32);

        const bytes_per_pixel: u32 = if (source_format == .bgra) 4 else 2;
        var stride_bits: c.UINT32 = 0;
        var signed_stride: i32 = if (actual_vtbl.GetUINT32.?(actual.?, &mt_default_stride, &stride_bits) >= 0)
            @bitCast(stride_bits)
        else
            0;
        if (signed_stride == 0) signed_stride = @intCast(width * bytes_per_pixel);

        return .{
            .gpa = gpa,
            .source = source.?,
            .reader = reader.?,
            .info = .{
                .width = width,
                .height = height,
                .fps = fps,
                .source_format = source_format,
            },
            .stride = @intCast(@abs(signed_stride)),
            .bottom_up = signed_stride < 0,
        };
    }

    pub fn getInfo(self: *const Capture) types.Info {
        return self.info;
    }

    pub fn start(self: *Capture, handler: types.FrameHandler, user: ?*anyopaque) !void {
        if (self.thread != null) return error.AlreadyStarted;
        self.handler = handler;
        self.user = user;
        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{}, captureLoop, .{self}) catch |err| {
            self.running.store(false, .release);
            return err;
        };
    }

    pub fn stop(self: *Capture) void {
        self.running.store(false, .release);
        // Flush wakes a blocked ReadSample. If it does not, the loop returns
        // after at most one frame interval and `join` still completes.
        _ = self.reader.lpVtbl.*.Flush.?(self.reader, stream_index);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    pub fn deinit(self: *Capture) void {
        self.stop();
        release(self.reader);
        release(self.source);
        if (!self.released) {
            self.released = true;
            _ = c.MFShutdown();
        }
        self.* = undefined;
    }

    fn captureLoop(self: *Capture) void {
        while (self.running.load(.acquire)) {
            var actual_stream: c.DWORD = 0;
            var flags: c.DWORD = 0;
            var timestamp: c.LONGLONG = 0;
            var sample: ?*c.IMFSample = null;

            const hr = self.reader.lpVtbl.*.ReadSample.?(
                self.reader,
                stream_index,
                0,
                &actual_stream,
                &flags,
                &timestamp,
                &sample,
            );
            if (hr < 0) {
                if (self.running.load(.acquire)) {
                    std.log.err("capture: ReadSample failed (HRESULT=0x{x})", .{@as(u32, @bitCast(hr))});
                }
                break;
            }

            if (sample) |value| {
                defer release(value);
                if ((flags & @as(c.DWORD, @intCast(c.MF_SOURCE_READERF_ERROR))) != 0) break;
                if ((flags & @as(c.DWORD, @intCast(c.MF_SOURCE_READERF_ENDOFSTREAM))) != 0) break;
                self.deliver(value, timestamp) catch |err| {
                    std.log.warn("capture: frame dropped ({s})", .{@errorName(err)});
                };
            }
        }
    }

    fn deliver(self: *Capture, sample: *c.IMFSample, timestamp: c.LONGLONG) !void {
        var buffer: ?*c.IMFMediaBuffer = null;
        try check(sample.lpVtbl.*.ConvertToContiguousBuffer.?(sample, &buffer));
        defer release(buffer.?);

        var data: [*c]c.BYTE = null;
        var max_length: c.DWORD = 0;
        var length: c.DWORD = 0;
        try check(buffer.?.lpVtbl.*.Lock.?(buffer.?, &data, &max_length, &length));
        defer _ = buffer.?.lpVtbl.*.Unlock.?(buffer.?);

        const source = data[0..length];
        var frame = switch (self.info.source_format) {
            .bgra => if (self.bottom_up)
                try convert.bgraToI420BottomUp(
                    self.gpa,
                    source,
                    self.stride,
                    self.info.width,
                    self.info.height,
                )
            else
                try convert.bgraToI420(
                    self.gpa,
                    source,
                    self.stride,
                    self.info.width,
                    self.info.height,
                ),
            .yuy2 => try convert.yuy2ToI420(
                self.gpa,
                source,
                self.stride,
                self.info.width,
                self.info.height,
            ),
            else => return error.UnsupportedFormat,
        };
        // Media Foundation timestamps are in 100 ns units.
        frame.pts = std.Io.Timestamp.fromNanoseconds(@intCast(@as(i128, timestamp) * 100));

        if (self.handler) |handler| {
            handler(frame, self.user);
        } else {
            frame.deinit();
        }
    }
};
