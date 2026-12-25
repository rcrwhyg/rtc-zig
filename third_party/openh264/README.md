# OpenH264 64-bit runtime and headers

This directory contains the minimal official headers required to compile the
OpenH264 C bridge and the official x64 runtime used by the Windows decode
lessons. The companion repository
<https://github.com/davidapp/rtcbook> only ships a 32-bit DLL; a 64-bit process
cannot load that binary.

| Field | Value |
|-------|-------|
| Version | OpenH264 2.0.0, tag commit `71374015cdf13f7aab4bc2d820f77905b3becfb8` |
| File | `win64/openh264-4.dll` |
| Source | <https://ciscobinary.openh264.org/openh264-2.0.0-win64.dll.bz2> |
| SHA-256 | `f4433e6f54c5168dfd5838f6adcde515aeaa4a3326a0e5f6b47e8304f0e6f369` |
| License | BSD-2-Clause, see `LICENSE` |

The headers in `include/wels/` are copied from
<https://github.com/cisco/openh264/tree/v2.0.0/codec/api/svc>. Their Git blob
IDs are:

| Header | Git blob SHA-1 |
|--------|----------------|
| `codec_api.h` | `a1326c8f054eafcce9124610e2e4a8dc467ff138` |
| `codec_app_def.h` | `1e26f9f277e073ffcce4fab52abc9c77c619ef51` |
| `codec_def.h` | `4f7eb9d88d07d87003cc855e40e834d9dd1de000` |
| `codec_ver.h` | `06d5efcd22bd5dcd57cca5a407c5fdbe14004cc9` |

The DLL is not linked. On Windows, `src/codec/openh264_windows.zig` resolves the
supplied path to a canonical absolute path, reads it with a 16 MiB cap, and
requires the SHA-256 above before calling the C bridge. The bridge uses
`LoadLibraryExA` with `LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR |
LOAD_LIBRARY_SEARCH_SYSTEM32`; a bare file name or a hash mismatch is rejected.
The C build and hash-comparison logic are cross-compiled from macOS, but real
DLL loading and decode still require native Windows verification.

```sh
rtc-zig run ch03/05_avi_decode -- --count 3
# or point at an exact, verified copy:
rtc-zig run ch03/05_avi_decode -- --dll C:\path\to\openh264-4.dll
```
