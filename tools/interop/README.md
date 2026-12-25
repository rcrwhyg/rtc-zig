# Interop harness

Builds the external **upstream** C++ code and compares it with the Zig port.
No MSVC is required: `zig c++` (clang + MinGW headers) compiles the reference
sources. `compat/` holds the two shims that make upstream's MSVC-only platform
detection work there.

The reference tree is not vendored in this repository. Clone
<https://github.com/davidapp/rtcbook> separately to `../rtcbook` when needed.
The public build has no interop targets, so normal development and CI never
depend on that external checkout.

## Static: wire bytes

```sh
zig build test      # compares the Zig encoders against those vectors
```

The checked-in vectors are frozen regression inputs. To refresh them, compile
the harness sources manually against `../rtcbook`, run it, and commit only the
generated vector file.

```sh
hello_codec emit              # name=HEX, one message per line
hello_codec parse cs 0000...  # decode a client-to-server frame
hello_codec parse sc 0000...  # decode a server-to-client frame
```

Design notes and results: `doc/rtcbook/hello-protocol.md` section 9.

## Live: real TCP sockets

```sh
tools/interop/run_live.sh 9100   # after manually building the three binaries
```

| Binary | Direction | What runs |
|--------|-----------|-----------|
| `hello_live` | C++ client → Zig server | upstream `DGrowBuffer` / `DHelloClient::HandleRecvBuffer`, two clients |
| `hello_server` | C++ server → Zig client | upstream `DTCPServer` + `DHelloServer::Process` |
| `hello_stress` | raw TCP → Zig server | fragmented, coalesced, unknown, oversized, truncated, 8 concurrent clients |

`run_live.sh` runs all three scenarios and exits non-zero on the first
failure. The upstream GUI is replaced by a console; protocol and networking
code are untouched apart from pinning the uninitialised
`DTCPServer::m_gCounter` in `hello_server.cpp` (see section 10.4 of the
protocol notes).
