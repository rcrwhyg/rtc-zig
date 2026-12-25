//! OpenH264 decoder wrapper.
//!
//! The DLL is loaded at run time by `codec/openh264_shim.c`, so a missing
//! codec is a normal error instead of a startup failure. Only the Windows
//! backend is implemented: the vendored binary is `openh264-4.dll`.

const std = @import("std");
const builtin = @import("builtin");

pub const Decoder = if (builtin.os.tag == .windows)
    @import("openh264_windows.zig").Decoder
else
    @import("openh264_stub.zig").Decoder;

/// Where the vendored DLL lives. The CLI first tries the executable directory
/// and then the repository copy.
pub const vendored_dll = "third_party/openh264/win64/openh264-4.dll";
pub const bare_dll = "openh264-4.dll";
