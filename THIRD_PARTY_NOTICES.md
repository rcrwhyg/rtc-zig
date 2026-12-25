# Third-Party Notices

The Apache-2.0/MIT dual license applies to original `rtc-zig` content. The
following third-party artifacts retain their own licenses.

## OpenH264

- Files:
  - `third_party/openh264/win64/openh264-4.dll`
  - `third_party/openh264/include/wels/*.h`
- Version: 2.0.0
- Project: <https://github.com/cisco/openh264>
- License: BSD-2-Clause, reproduced in `third_party/openh264/LICENSE`.

## External reference project

The companion repository <https://github.com/davidapp/rtcbook> is not included
in this repository. Its source code is MIT-licensed; that license does not
cover the book text, figures, or layout.

Two media samples from that MIT-licensed repository are retained under
`testdata/rtcbook/` so the BMP/AVI lessons run without network access:

- `testdata/rtcbook/Data/Image/24bit.bmp`
- `testdata/rtcbook/ch03/04_AVIPlayer/example.avi`
- License copy: `testdata/rtcbook/LICENSE`
- Provenance, commit IDs, blob IDs, and SHA-256 values:
  `testdata/rtcbook/README.md`

## CI actions

GitHub Actions workflows use `actions/checkout` (MIT) and
`mlugg/setup-zig` (MIT). Both actions are pinned to immutable commit SHAs in
`.github/workflows/ci.yml`.
