//! OpenH264 decoder wrapper.
//!
//! The DLL is loaded at run time by `codec/openh264_shim.c`, so a missing
//! codec is a normal error instead of a startup failure. The Windows backend
//! accepts only the hash-pinned x64 OpenH264 2.0.0 binary.

const std = @import("std");
const builtin = @import("builtin");

pub const Decoder = if (builtin.os.tag == .windows)
    @import("openh264_windows.zig").Decoder
else
    @import("openh264_stub.zig").Decoder;

pub const binary = @import("openh264_binary.zig");

/// Relative path of the hash-pinned DLL distributed with the source tree.
pub const vendored_dll = "third_party/openh264/win64/openh264-4.dll";
pub const trusted_sha256 = binary.trusted_sha256;
