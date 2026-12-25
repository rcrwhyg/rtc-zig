#!/usr/bin/env python3
"""Independent vectors for src/rtc/stun.zig, src/rtc/ice.zig and turn.zig.

Only the Python standard library is used. The expected values embedded in the
Zig tests come from this script (plus the RFC 7748 and RFC 5389 examples).

    python tools/ice_turn_vectors.py

It prints:
  * pair priorities for the RFC 8445 formula
  * a STUN Binding request with MESSAGE-INTEGRITY and FINGERPRINT
  * the RFC 5389 long-term credential key example
"""

import hashlib
import hmac
import struct
import zlib

TRANSACTION_ID = bytes.fromhex("0123456789abcdef10325476")
MAGIC_COOKIE = 0x2112A442


def attribute(kind: int, value: bytes) -> bytes:
    padding = (-len(value)) % 4
    return struct.pack(">HH", kind, len(value)) + value + b"\0" * padding


def stun_with_integrity(attributes: bytes, key: bytes) -> bytes:
    # MESSAGE-INTEGRITY: header length ends at the attribute; HMAC covers the
    # header (with that length) plus everything before the attribute.
    mi_length = len(attributes) + 24
    header = struct.pack(">HHI", 0x0001, mi_length, MAGIC_COOKIE) + TRANSACTION_ID
    digest = hmac.new(key, header + attributes, hashlib.sha1).digest()

    body = attributes + struct.pack(">HH", 0x0008, 20) + digest
    # FINGERPRINT: header length includes the attribute; CRC covers the rest.
    fp_length = len(body) + 8
    header = struct.pack(">HHI", 0x0001, fp_length, MAGIC_COOKIE) + TRANSACTION_ID
    crc = (zlib.crc32(header + body) ^ 0x5354554E) & 0xFFFFFFFF
    return header + body + struct.pack(">HHI", 0x8028, 4, crc)


def pair_priority(controlling: int, controlled: int) -> int:
    return (2**32) * min(controlling, controlled) + 2 * max(controlling, controlled) + int(
        controlling > controlled
    )


def main() -> None:
    print("pair(100,100)", pair_priority(100, 100))
    print("pair(200,100)", pair_priority(200, 100))
    print("pair(100,200)", pair_priority(100, 200))

    attributes = attribute(0x0006, b"alice") + attribute(0x0024, struct.pack(">I", 30))
    message = stun_with_integrity(attributes, b"secret")
    print("stun_mi_fp", message.hex())

    print("long_term_key", hashlib.md5(b"user:realm:pass").hexdigest())


if __name__ == "__main__":
    main()
