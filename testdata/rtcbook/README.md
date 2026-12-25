# rtcbook sample provenance

These two media files come from the companion repository
<https://github.com/davidapp/rtcbook>. They are retained so the BMP and AVI
lessons run offline in a fresh clone without vendoring the reference source
tree.

## License and scope

- Upstream repository: <https://github.com/davidapp/rtcbook>
- Checked branch/date: `main`, 2026-12-25
- Upstream license: MIT (`Copyright (c) 2021 David`)
- License copy: [`LICENSE`](LICENSE)
- No additional `COPYING`, `NOTICE`, or third-party restriction file exists in
  the upstream repository tree.
- Only the two sample files below are copied. No upstream C++ source, project
  files, tools, WTL, libyuv, or OpenH264 files from that repository are stored
  here.

## File record

| Local file | Upstream path | First commit | Git blob SHA-1 | SHA-256 | Bytes |
|------------|---------------|--------------|----------------|---------|-------|
| `Data/Image/24bit.bmp` | `Data/Image/24bit.bmp` | `1826c114f13b` (2021-10-15) | `64ce366b4c3aa6ceeb79a027a34253548d625021` | `25c412c03efe0d962682621ddbf99d8478b3c5f2396032bc875298bd2d8214c4` | 454,406 |
| `ch03/04_AVIPlayer/example.avi` | `ch03/04_AVIPlayer/example.avi` | `052166e08c37` (2023-10-28) | `dabce398b25f6f1b5d29e85047d3aea485743577` | `60f6a6743ff96850fba153c5b09123bb6f86bc687a73ed53850a3a1fefda9f6e` | 829,208 |

The upstream URLs are:

- <https://github.com/davidapp/rtcbook/blob/main/Data/Image/24bit.bmp>
- <https://github.com/davidapp/rtcbook/blob/main/ch03/04_AVIPlayer/example.avi>

The copied files matched the upstream `main` blobs exactly when this record was
created.

## Used by

- `ch02/01_bitmap_viewer`
- `ch03/04_avi_player`
- `ch03/05_avi_decode`
- `ch03/06_avi_playback`
- `ch05/01_av_sync`

## Update procedure

Before replacing either sample:

1. Re-check the upstream root `LICENSE` and repository tree for new
   restrictions.
2. Download the candidate to a temporary directory outside this repository.
3. Verify the SHA-256 and inspect the media size/format.
4. Update this table and `THIRD_PARTY_NOTICES.md` in the same change.

Do not turn this directory into a copy of the upstream source tree.
