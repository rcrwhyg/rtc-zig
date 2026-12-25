# Test fixtures

Media copied from the MIT-licensed companion repository is isolated under
`rtcbook/`; see [`rtcbook/README.md`](rtcbook/README.md) for legal provenance,
hashes, upstream commits, and update rules.

Binary media generated with ffmpeg 7.0.1. They are small and deterministic
enough for unit tests; do not edit them by hand.

## MP4

```sh
ffmpeg -y -f lavfi -i testsrc=size=160x120:rate=10 -t 1 \
  -c:v libx264 -pix_fmt yuv420p -movflags +faststart \
  testdata/mp4/tiny.mp4
```

160x120 H.264, 10 frames, 1 second, one `avc1` video track. Used by
`src/file/mp4.zig` and `ch06/03_mp4_info`.

## JPEG

```sh
ffmpeg -y -f lavfi -i color=c=red:s=16x16 -frames:v 1 -q:v 2 \
  testdata/jpeg/red_16x16_420.jpg
ffmpeg -y -f lavfi -i testsrc=size=32x32:rate=1 -frames:v 1 \
  -pix_fmt yuvj444p -q:v 2 testdata/jpeg/testsrc_32x32_444.jpg
ffmpeg -y -v error -i testdata/jpeg/testsrc_32x32_444.jpg \
  -f rawvideo -pix_fmt rgb24 testdata/jpeg/testsrc_32x32_444.rgb
```

`red_16x16_420.jpg` is a 4:2:0 baseline JPEG; `testsrc_32x32_444.jpg` is
4:4:4. The `.rgb` file is ffmpeg's decoded reference (3072 bytes) used by
`src/file/jpeg.zig` to bound the per-pixel difference.

## Deflate

```sh
python -c 'import zlib,gzip,pathlib; text="".join(f"line {i}: the quick brown fox jumps over the lazy dog; deflate should find this repeat.\n" for i in range(2000)); p=pathlib.Path("testdata/deflate"); (p/"plain.txt").write_bytes(text.encode()); (p/"python_zlib.bin").write_bytes(zlib.compress(text.encode(),6)); (p/"python_gzip.gz").write_bytes(gzip.compress(text.encode(),6,mtime=0))'
```

`plain.txt` is 176,890 bytes of repeated text; the two compressed files are
Python's zlib/gzip output used by `src/codec/deflate.zig` to prove that Zig can
decompress another implementation's streams. The reverse direction is checked
by having Python decompress a file written by `ch06/01_deflate`.
