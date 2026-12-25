#!/usr/bin/env python3
"""Independent CRC-32c vectors for src/rtc/sctp.zig.

    python tools/sctp_vectors.py

The first value is the standard CRC-32c check value. The second is the
checksum of the DATA packet built by the unit test: ports 5000, verification
tag 0x11223344, DATA chunk with TSN 77 and payload "hello".
"""

import struct

POLY = 0x82F63B78


def crc32c(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ POLY if crc & 1 else crc >> 1
    return crc ^ 0xFFFFFFFF


def main() -> None:
    print("check_value", hex(crc32c(b"123456789")))

    header = bytes.fromhex("13881388") + struct.pack(">I", 0x11223344) + b"\0" * 4
    chunk = bytes.fromhex("000300150000004d0000000000000033") + b"hello" + b"\0" * 3
    print("packet_crc", hex(crc32c(header + chunk)))
    print("packet_len", len(header + chunk))


if __name__ == "__main__":
    main()
