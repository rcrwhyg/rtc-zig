//! OpenH264 backend for platforms without a codec binary.

const std = @import("std");
const Frame = @import("../video/frame.zig").Frame;

pub const Decoder = struct {
    pub fn lastError() []const u8 {
        return "OpenH264 decoding is only implemented on Windows";
    }

    pub fn init(gpa: std.mem.Allocator, io: std.Io, dll_path: []const u8) !Decoder {
        _ = gpa;
        _ = io;
        _ = dll_path;
        return error.UnsupportedPlatform;
    }

    pub fn deinit(self: *Decoder) void {
        _ = self;
    }

    pub fn decode(
        self: *Decoder,
        gpa: std.mem.Allocator,
        access_unit: []const u8,
        width: u32,
        height: u32,
    ) !?Frame {
        _ = self;
        _ = gpa;
        _ = access_unit;
        _ = width;
        _ = height;
        return error.UnsupportedPlatform;
    }

    pub fn flush(
        self: *Decoder,
        gpa: std.mem.Allocator,
        width: u32,
        height: u32,
    ) !?Frame {
        _ = self;
        _ = gpa;
        _ = width;
        _ = height;
        return error.UnsupportedPlatform;
    }
};
