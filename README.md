# rtc-zig

[![CI](https://github.com/rcrwhyg/rtc-zig/actions/workflows/ci.yml/badge.svg)](https://github.com/rcrwhyg/rtc-zig/actions/workflows/ci.yml)

A Zig 0.17 RTC study project organized around the table of contents of
**《RTC程序设计：实时音视频权威指南》** (戴维, 电子工业出版社, 2024,
ISBN 9787121472220) and the runnable reference modules in
[davidapp/rtcbook](https://github.com/davidapp/rtcbook) (MIT).

The goal is not a line-by-line translation. Where the companion repository has
a runnable reference project, the Zig version uses the standard library when it
already covers the concept and focused modules otherwise. Chapters without an
upstream runnable project are original Zig teaching implementations based on
the verified table-of-contents topics and public specifications, not claims
about the book's detailed text. The C++ repository is the external behavioral
reference and is intentionally not vendored here. This is a teaching and
verification project, not a complete production WebRTC stack.

[Rivulet](https://github.com/rcrwhyg/rivulet) is the production-oriented,
pure-Zig streaming server and reusable library family. `rtc-zig` treats it as a
strong reference and the preferred provider for future production RTC
capabilities; this repository keeps bounded teaching implementations and
verification assets instead of maintaining a second production stack. The
boundary and dependency gates are recorded in
[`doc/architecture/rivulet.md`](doc/architecture/rivulet.md). Rivulet packages
are not published dependencies of this build yet.

An optional native GUI teaching workbench is planned separately from the headless
core and CLI. Its research, candidate comparison and staged gates are in
[`doc/architecture/gui.md`](doc/architecture/gui.md). No GUI framework, GUI
executable or GUI dependency exists in the current default build; DVUI + SDL3 is
only the G0 candidate awaiting verification and explicit dependency approval.

## Status

`ready` below means that the named lesson or module compiles and has test,
vector, or runnable evidence on a supported host. It does not mean complete RFC
coverage or native runtime support on every platform. The canonical completion
taxonomy and support matrix are in [`doc/roadmap.md`](doc/roadmap.md).
“TOC chN” identifies the book table-of-contents topic used for project
navigation; unless explicitly marked as a reference port, the lesson is a
project-original implementation rather than a claim about the book's text.

| Area | State |
|------|-------|
| Zig 0.17 project, CLI, tests | ready |
| Common byte reader/writer | ready |
| Common TCP helpers | ready (Windows: no connect timeout) |
| Common time and message queue | ready |
| HelloRTC protocol, server and client | ready (bounded 500-frame send queue; full queue drops the newest frame) |
| Protocol byte-compatibility with the C++ original | verified by generated vectors |
| Live TCP interop with the C++ original | verified during development; harness sources retained, no source vendored |
| TOC ch1 lessons | HelloWorld, BufferViewer, TextViewer and HelloRTC ready |
| TOC ch2 BMP lesson | ready |
| TOC ch2 capture (enumerate + I420 frames) | ready on Windows (Media Foundation) |
| TOC ch2 capture pipeline (bounded queue, drop, latency) | ready (synthetic mode needs no camera) |
| TOC ch3 render queue lesson | ready |
| TOC ch3 AVI container lesson | ready (parser and frame index) |
| TOC ch3 AVI decode lesson | ready (OpenH264 loaded at run time) |
| TOC ch3 AVI playback lesson | ready (decode -> bounded queue -> paced consumer) |
| TOC ch4 WAV lesson | ready (PCM formats, WAV read/write, generated tone) |
| TOC ch4 devices/capture lessons | ready (Windows WASAPI enumeration and capture) |
| TOC ch4 AGC/VAD lesson | ready (synthetic quiet/loud/silence, gain and activity stats) |
| TOC ch4 AEC/ANS lesson | ready (project-original NLMS and spectral-subtraction teaching models) |
| TOC ch5 A/V sync lesson | ready (audio master clock, wait/drop scheduler, drift stats) |
| TOC ch5 audio render lesson | ready (Windows WASAPI sine playback) |
| TOC ch5 mix/resample lesson | ready (two tones, clipping stats, WAV output) |
| TOC ch6 JPEG viewer | ready (baseline 4:4:4/4:2:2/4:2:0, RGB24/PPM) |
| TOC ch6 Deflate lesson | ready (raw/zlib/gzip, Python cross-check) |
| TOC ch6 MP4 info | ready (box tree, sample table, keyframes) |
| TOC ch7 SDP lesson | ready (parse, answer, codec intersection) |
| TOC ch7 STUN lesson | ready (binding, XOR-MAPPED-ADDRESS) |
| TOC ch7 RTP/RTCP lesson | ready (RTP header/extension, SR + SDES + BYE) |
| TOC ch7 RTCP feedback lesson | ready (NACK/PLI/FIR/REMB/TWCC) |
| TOC ch7 DTLS lesson | ready (cookie exchange, X25519, PRF, AES-GCM Finished) |
| TOC ch7 ICE lesson | ready (candidates, checklist, nomination, STUN checks) |
| TOC ch7 TURN lesson | ready (allocate, permissions, ChannelData) |
| TOC ch7 SCTP lesson | ready (association, gap SACK, retransmission, DCEP) |
| TOC ch7 real UDP link | ready (STUN binding, RTP loss/reorder, RTCP receiver report over loopback sockets) |
| TOC ch7 DTLS over UDP | ready (fragmented ClientHello, retransmission timer, cookie exchange) |
| TOC ch7 SRTP over UDP | ready (RFC 5764 export, AES-CM/HMAC-SHA1-80, tamper rejection) |
| TOC ch7 SRTCP lesson | ready (E flag, 31-bit index, replay window, ROC estimator) |
| TOC ch7 AES-GCM lesson | ready (RFC 7714 AES-128/256-GCM for SRTP/SRTCP, E=0 tagging) |
| TOC ch7 DTLS auth lesson | ready (ECDSA P-256 ServerKeyExchange signature) |
| TOC ch7 X.509 certificate lesson | ready (self-signed P-256 DER, Certificate message, chain to SKE) |
| TOC ch7 CertificateVerify lesson | ready (transcript hash signature, negative cases) |
| TOC ch7 SRTP MKI lesson | ready (key rotation, AES-CM and AEAD layouts, unauthenticated MKI) |
| TOC ch7 X.509 chain lesson | ready (validity, keyUsage, pathLen, IPv4/IPv6 SAN, DNS/URI/IP nameConstraints, CRL, basic OCSP; OpenSSL cross-check) |
| TOC ch7 SRTP key-rate lesson | ready (non-zero KDR, two-interval cache, Node vectors) |
| TOC ch7 ICE over UDP | ready (role conflict/487, nomination, consent expiry) |
| TOC ch7 TURN relay server | ready (allocation, permissions, channels, bidir media, expiry) |
| TOC ch7 SCTP runtime | ready (cwnd, RTO, retransmission, RE-CONFIG, FORWARD-TSN) |
| TOC ch7 ICE restart | ready (ufrag/password rotation, checklist and consent reset, role kept) |
| TOC ch7 ICE-TCP | ready (RFC 6544 pairing, passive listener, RFC 4571 framing) |
| TOC ch7 TURN auth | ready (401/438/441/486/442, quotas, EVEN-PORT, reservation token) |
| TOC ch7 TURN over TCP | ready (RFC 6062 Connect, ConnectionBind, raw relay) |
| TURN transaction cache | ready (40-second/1024-entry cache, request fingerprint, Refresh(0) and pending/completed Connect replay) |
| TURN incoming TCP peer | ready (real loopback ConnectionAttempt, ConnectionBind and bidirectional raw bytes) |
| TURN TLS control connection | ready (minimal TLS 1.2 C02B/X25519/P256/AES-GCM server; OpenSSL s_client verified) |
| TOC ch7 SCTP AUTH | ready (RFC 4895 SHA-1/SHA-256, keyring, tamper detection) |
| TOC ch7 SCTP paths | ready (heartbeats, RTT election, failover, PMTU probes) |
| TOC ch7 SCTP re-config | ready (add streams, SSN reset, Last TSN) |
| TOC ch7 indirect / delta CRLs | ready (CRLNumber, DeltaCRLIndicator, CertificateIssuer, removeFromCRL; OpenSSL verified) |
| TOC ch8 congestion lesson | ready (delay + loss AIMD on a simulated link) |
| TOC ch8 jitter buffer lesson | ready (fixed vs adaptive playout) |
| TOC ch8 recovery lesson | ready (NACK vs XOR FEC) |
| TOC ch9 pipeline lesson | ready (backpressure vs drop policies) |
| TOC ch9 topology lesson | ready (mesh, SFU, MCU cost) |
| TOC ch10 metrics lesson | ready (success, stalls, bitrate) |
| TOC ch10 quality lesson | ready (PSNR, SSIM) |
| TOC ch10 external quality tools | ready (Y4M/WAV assets for libvmaf and PESQ; no reimplementation) |
| TOC ch9 multi-node loopback | ready (three real UDP clients through a relay, loss and delay) |
| Video pixel formats and frame container | ready |
| Colour matrices and I420 geometry | ready (BT.601/709 limited+full, plus exact 20-bit paths; BT.709 full is an extension) |
| Format conversion (BGR24, YUY2, I420) | ready |
| Reference coverage | the upstream repository contains `Common/` and `ch01`-`ch04`; `ch04` only enumerates audio devices. All Zig lesson IDs are project-defined, with source-port, replacement, and original work explicitly distinguished in the chapter map |
| Implemented lessons | 64 lessons and 409 test declarations; macOS Zig 0.17.1 `zig build verify` verified |
| Platform runtime | Windows has Media Foundation, WASAPI, and hash-pinned OpenH264; macOS/Linux run pure-Zig modules; Android/iOS are compile-check only |
| Protocol completeness | teaching subsets with explicit gaps tracked in [`doc/rfc/README.md`](doc/rfc/README.md) and the roadmap |
| AI collaboration and RFC map | ready (`AGENTS.md`, project skills, learning path, `doc/rfc/`) |
| GUI workbench | planned (`G0-GUI-GATE` second revalidation and interaction fix retests passed; dependency gate not passed; no GUI code or dependency in this repository) |

See [`doc/roadmap.md`](doc/roadmap.md) for the full plan.

## Requirements

- Zig **0.17.1** (`zig version` must print `0.17.1`). This is the current
  official stable release confirmed on 2026-12-25.
- No third-party Zig dependencies at this time.
- GUI work is planned under `G0-GUI-GATE`; the default build stays headless and
  cannot acquire a GUI dependency before that gate is approved.
- Windows has Media Foundation, WASAPI and OpenH264 backends. macOS 0.17.1 is
  verified for 409 tests, `zig build verify`, representative lessons and
  `zig build -Dtarget=x86_64-windows`; platform-only lessons report
  `UnsupportedPlatform` and exit cleanly. GitHub Actions adds native
  Linux/macOS/Windows verification plus Android and iOS compile checks. See
  [`doc/setup.md`](doc/setup.md) section 7.1.

## Commands

```sh
zig build                 # build the CLI into zig-out/bin
zig build verify          # tests, formatting, lesson list and CLI smoke lessons
zig build run -- list     # list lessons
zig build run -- run ch01/00_hello_world
zig build test            # unit tests
zig build fmt             # format sources
zig build fmt-check       # verify formatting (CI-friendly)
python3 tools/check_rfc_status.py --offline  # RFC manifest and document coverage
```

## Layout

```text
src/
  root.zig              public library root
  main.zig              CLI and lesson dispatcher
  common/               types, byte buffers, later net/queue/time
  protocol/             wire formats (HelloRTC today)
  video/                pixel formats, colour, I420, frame, capture backends
  audio/                PCM formats, WAV, test signals, WASAPI I/O, AEC/ANS
  av/                   audio-master clock and video presentation schedule
  file/                 BMP, AVI, JPEG and MP4 containers
  codec/                H.264 (runtime OpenH264) and Deflate wrappers
  rtc/                  SDP, STUN, ICE, TURN (messages + relay), DTLS, X.509, RTP,
                        RTCP, feedback, SCTP (codec + send runtime), SRTP, congestion,
                        pacer, jitter buffer, FEC, pipeline, metrics
  chapters/             runnable lessons, grouped by TOC topic with project-defined IDs
doc/
  architecture/         Rivulet boundaries and optional native GUI design/gates
  ai/                   AI context routing, task workflow and handoff rules
  learning/             staged RTC learning path
  rfc/                  project protocol baselines, current RFC status and gaps
  rtcbook/              book metadata, chapter map, protocol notes, external reference
  zig/                  Zig 0.17 API notes and build cookbook
  rtc/                  domain knowledge for the RTC lessons
  roadmap.md            implementation plan and status
testdata/               generated fixtures plus two MIT-recorded rtcbook samples
third_party/            OpenH264 headers and x64 runtime with their license
tools/interop/          optional C++ interop harness sources
.agents/skills/         project-local lesson-authoring skill for agents working in this repo
AGENTS.md               project rules and conventions
```

## Reference material

- **Where work stopped / what is next**: [`doc/status.md`](doc/status.md)
- Setting up on a new machine: [`doc/setup.md`](doc/setup.md)
- AI collaboration manual: [`doc/ai/collaboration.md`](doc/ai/collaboration.md)
- RTC learning path: [`doc/learning/README.md`](doc/learning/README.md)
- RFC baseline and migration index: [`doc/rfc/README.md`](doc/rfc/README.md)
- External reference and path mapping: [`doc/rtcbook/external-reference.md`](doc/rtcbook/external-reference.md)
- Canonical external source: <https://github.com/davidapp/rtcbook>
- Book table of contents and metadata: [`doc/rtcbook/overview.md`](doc/rtcbook/overview.md)
- C++ to Zig mapping: [`doc/rtcbook/chapter-map.md`](doc/rtcbook/chapter-map.md)
- Reference defects and intentional deviations: [`doc/rtcbook/reference-defects.md`](doc/rtcbook/reference-defects.md)
- Zig 0.17 differences: [`doc/zig/0.17-notes.md`](doc/zig/0.17-notes.md)

## License

Original `rtc-zig` code and documentation are dual-licensed under
[Apache-2.0](LICENSE-APACHE) or the [MIT License](LICENSE-MIT), at your option.
See [NOTICE](NOTICE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for
third-party components.

The companion source repository is referenced by link and is not redistributed.
Book text, figures, and layout are not included and remain the rights of their
respective holders.
