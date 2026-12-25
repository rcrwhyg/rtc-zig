# rtc-zig

[![CI](https://github.com/rcrwhyg/rtc-zig/actions/workflows/ci.yml/badge.svg)](https://github.com/rcrwhyg/rtc-zig/actions/workflows/ci.yml)

A Zig 0.17 implementation of the lessons from **《RTC程序设计：实时音视频权威指南》** (戴维, 电子工业出版社, 2024, ISBN 9787121472220), based on the companion repository [davidapp/rtcbook](https://github.com/davidapp/rtcbook) (MIT).

The goal is not a line-by-line translation. Each chapter is re-implemented with
Zig's standard library where it already covers the concept, and with focused
modules where it does not. The companion C++ repository is the external
behavioral reference and is intentionally not vendored here.

## Status

| Area | State |
|------|-------|
| Zig 0.17 project, CLI, tests | ready |
| Common byte reader/writer | ready |
| Common TCP helpers | ready (Windows: no connect timeout) |
| Common time and message queue | ready |
| HelloRTC protocol, server and client | ready (bounded 500-frame send queue; full queue drops the newest frame) |
| Protocol byte-compatibility with the C++ original | verified by generated vectors |
| Live TCP interop with the C++ original | verified during development; harness sources retained, no source vendored |
| Chapter 1 lessons | HelloWorld, BufferViewer, TextViewer and HelloRTC ready |
| Chapter 2 BMP lesson | ready |
| Chapter 2 capture (enumerate + I420 frames) | ready on Windows (Media Foundation) |
| Chapter 2 capture pipeline (bounded queue, drop, latency) | ready (synthetic mode needs no camera) |
| Chapter 3 render queue lesson | ready |
| Chapter 3 AVI container lesson | ready (parser and frame index) |
| Chapter 3 AVI decode lesson | ready (OpenH264 loaded at run time) |
| Chapter 3 AVI playback lesson | ready (decode -> bounded queue -> paced consumer) |
| Chapter 4 WAV lesson | ready (PCM formats, WAV read/write, generated tone) |
| Chapter 4 mix/resample lesson | ready (two tones, clipping stats, WAV output) |
| Chapter 4 WASAPI lessons | ready (devices, capture to WAV, render a tone) |
| Chapter 4 AGC/VAD lesson | ready (synthetic quiet/loud/silence, gain and activity stats) |
| Chapter 5 A/V sync lesson | ready (audio master clock, wait/drop scheduler, drift stats) |
| Chapter 5 AEC/ANS lesson | ready (NLMS echo canceller, spectral-subtraction ANS) |
| Chapter 6 JPEG viewer | ready (baseline 4:4:4/4:2:2/4:2:0, RGB24/PPM) |
| Chapter 6 Deflate lesson | ready (raw/zlib/gzip, Python cross-check) |
| Chapter 6 MP4 info | ready (box tree, sample table, keyframes) |
| Chapter 7 SDP lesson | ready (parse, answer, codec intersection) |
| Chapter 7 STUN lesson | ready (binding, XOR-MAPPED-ADDRESS) |
| Chapter 7 RTP/RTCP lesson | ready (RTP header/extension, SR + SDES + BYE) |
| Chapter 7 RTCP feedback lesson | ready (NACK/PLI/FIR/REMB/TWCC) |
| Chapter 7 DTLS lesson | ready (cookie exchange, X25519, PRF, AES-GCM Finished) |
| Chapter 7 ICE lesson | ready (candidates, checklist, nomination, STUN checks) |
| Chapter 7 TURN lesson | ready (allocate, permissions, ChannelData) |
| Chapter 7 SCTP lesson | ready (association, gap SACK, retransmission, DCEP) |
| Chapter 7 real UDP link | ready (STUN binding, RTP loss/reorder, RTCP receiver report over loopback sockets) |
| Chapter 7 DTLS over UDP | ready (fragmented ClientHello, retransmission timer, cookie exchange) |
| Chapter 7 SRTP over UDP | ready (RFC 5764 export, AES-CM/HMAC-SHA1-80, tamper rejection) |
| Chapter 7 SRTCP lesson | ready (E flag, 31-bit index, replay window, ROC estimator) |
| Chapter 7 AES-GCM lesson | ready (RFC 7714 AES-128/256-GCM for SRTP/SRTCP, E=0 tagging) |
| Chapter 7 DTLS auth lesson | ready (ECDSA P-256 ServerKeyExchange signature) |
| Chapter 7 X.509 certificate lesson | ready (self-signed P-256 DER, Certificate message, chain to SKE) |
| Chapter 7 CertificateVerify lesson | ready (transcript hash signature, negative cases) |
| Chapter 7 SRTP MKI lesson | ready (key rotation, AES-CM and AEAD layouts, unauthenticated MKI) |
| Chapter 7 X.509 chain lesson | ready (validity, keyUsage, pathLen, SAN, CRL; OpenSSL cross-check) |
| Chapter 7 SRTP key-rate lesson | ready (non-zero KDR, two-interval cache, Node vectors) |
| Chapter 7 ICE over UDP | ready (role conflict/487, nomination, consent expiry) |
| Chapter 7 TURN relay server | ready (allocation, permissions, channels, bidir media, expiry) |
| Chapter 7 SCTP runtime | ready (cwnd, RTO, retransmission, RE-CONFIG, FORWARD-TSN) |
| Chapter 7 ICE restart | ready (ufrag/password rotation, checklist and consent reset, role kept) |
| Chapter 7 ICE-TCP | ready (RFC 6544 pairing, passive listener, RFC 4571 framing) |
| Chapter 7 TURN auth | ready (401/438/441/486/442, quotas, EVEN-PORT, reservation token) |
| Chapter 7 TURN over TCP | ready (RFC 6062 Connect, ConnectionBind, raw relay) |
| Chapter 7 SCTP AUTH | ready (RFC 4895 SHA-1/SHA-256, keyring, tamper detection) |
| Chapter 7 SCTP paths | ready (heartbeats, RTT election, failover, PMTU probes) |
| Chapter 7 SCTP re-config | ready (add streams, SSN reset, Last TSN) |
| Chapter 8 congestion lesson | ready (delay + loss AIMD on a simulated link) |
| Chapter 8 jitter buffer lesson | ready (fixed vs adaptive playout) |
| Chapter 8 recovery lesson | ready (NACK vs XOR FEC) |
| Chapter 9 pipeline lesson | ready (backpressure vs drop policies) |
| Chapter 9 topology lesson | ready (mesh, SFU, MCU cost) |
| Chapter 10 metrics lesson | ready (success, stalls, bitrate) |
| Chapter 10 quality lesson | ready (PSNR, SSIM) |
| Chapter 10 external quality tools | ready (Y4M/WAV assets for libvmaf and PESQ; no reimplementation) |
| Chapter 9 multi-node loopback | ready (three real UDP clients through a relay, loss and delay) |
| Video pixel formats and frame container | ready |
| Colour matrices and I420 geometry | ready (BT.601/709 limited+full, plus exact 20-bit paths; BT.709 full is an extension) |
| Format conversion (BGR24, YUY2, I420) | ready |
| All chapters 1-10 ported | ready (392 tests, 62 lessons; macOS 0.17.1 verified) |
| AI collaboration and RFC map | ready (`AGENTS.md`, project skills, learning path, `doc/rfc/`) |

See [`doc/roadmap.md`](doc/roadmap.md) for the full plan.

## Requirements

- Zig **0.17.1** (`zig version` must print `0.17.1`). This is the current
  official stable release confirmed on 2026-12-25.
- No third-party Zig dependencies at this time.
- Windows has Media Foundation, WASAPI and OpenH264 backends. macOS 0.17.1 is
  verified for 392 tests, `zig build verify`, representative lessons and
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
  chapters/             runnable lessons, grouped by book chapter
doc/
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
