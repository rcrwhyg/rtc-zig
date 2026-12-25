// Prelude for compiling the upstream C++ sources with MinGW/clang.
//
// `davidapp/rtcbook/Common/DConfig.h` picks the Windows configuration only when
// `_MSC_VER` is defined. Defining it for the whole translation unit breaks
// MinGW's own headers (`__uuidof` handling in unknwnbase.h), so this prelude:
//
//   1. pulls in <winsock2.h> and <windows.h> while the environment is still a
//      normal clang/MinGW one,
//   2. defines `_MSC_VER` only long enough for DConfig.h to select
//      DConfig_Win.h, whose own system includes are then no-ops,
//   3. undefines it again.
//
// DConfig.h has `#pragma once`, so later inclusions from DTypes.h are skipped.
#pragma once

// DConfig_Win.h defines UNICODE after the fact, which would make the prelude's
// <windows.h> bind the A variants of every API. Set them first.
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif

#include <winsock2.h>
#include <windows.h>

#define _MSC_VER 1938
#include "DConfig.h"
#undef _MSC_VER
