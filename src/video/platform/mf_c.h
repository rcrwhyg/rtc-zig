// Minimal surface for the Media Foundation backend.
//
// Zig 0.17 removed `@cImport`, so this header is translated once by the build
// step in `build.zig` and imported as a generated module.
#pragma once

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX

#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfobjects.h>
#include <mfreadwrite.h>
#include <mferror.h>
