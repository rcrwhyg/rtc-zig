"""Print the chunk tree of a RIFF file.

Kept as an independent reference: `src/file/avi.zig` is checked against the
same numbers this prints. Deliberately tiny and dependency-free.

    python tools/riff_dump.py testdata/rtcbook/ch03/04_AVIPlayer/example.avi
"""

import struct
import sys


def fourcc(raw):
    return raw.decode("latin-1")


def walk(data, start, end, depth):
    offset = start
    while offset + 8 <= end:
        chunk_id = data[offset : offset + 4]
        size = struct.unpack("<I", data[offset + 4 : offset + 8])[0]
        print("%s%s size=%d at=%d" % ("  " * depth, fourcc(chunk_id), size, offset))
        if chunk_id in (b"RIFF", b"LIST"):
            walk(data, offset + 12, min(offset + 8 + size, end), depth + 1)
        offset += 8 + size + (size & 1)


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    data = open(sys.argv[1], "rb").read()
    walk(data, 0, len(data), 0)
    return 0


if __name__ == "__main__":
    sys.exit(main())
