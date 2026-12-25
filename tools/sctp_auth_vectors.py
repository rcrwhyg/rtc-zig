#!/usr/bin/env python3
"""Independent RFC 4895 AUTH vectors.

The SCTP packet is the one built by `buildAuthenticatedPacket` in
`ch07/28_sctp_auth`: common header, one DATA chunk ("hello auth") and one
AUTH chunk. To authenticate, the checksum and the AUTH HMAC field are set to
zero and the HMAC is computed over the rest of the packet. Python's `hmac`
module is independent of Zig's implementation, so agreeing on these bytes
validates the Zig side.

Run: python tools/sctp_auth_vectors.py
"""

import hashlib
import hmac

KEY = b"sctp-shared-key"

# [checksum field] [chunks ...]; the HMAC field starts at byte 48 in both.
PACKETS = {
    "sha1": bytes.fromhex(
        "13881388aabbccdd233099a7"
        "0003001a000003e8000000000000003368656c6c6f20617574680000"
        "0f00001c00010001"
        "e6fb9ab84128653bb48ac0f8a7348f82a8d11f6b"
    ),
    "sha256": bytes.fromhex(
        "13881388aabbccddf9718da9"
        "0003001a000003e8000000000000003368656c6c6f20617574680000"
        "0f00002800010002"
        "59c64e01740527aa9cb51e037ea232a69e842b29aca560cc22b1c96dfc81a4c6"
    ),
}

HMAC_LENGTH = {"sha1": 20, "sha256": 32}


def authenticate(packet: bytes) -> bytes:
    body = bytearray(packet)
    body[8:12] = b"\0" * 4
    # The key id is at bytes 44..46, the HMAC identifier at 46..48.
    algorithm = {"0001": "sha1", "0002": "sha256"}[packet[46:48].hex()]
    length = HMAC_LENGTH[algorithm]
    body[48 : 48 + length] = b"\0" * length
    digest = hmac.new(KEY, bytes(body), hashlib.sha1 if algorithm == "sha1" else hashlib.sha256).digest()
    return digest


def main() -> None:
    for name, packet in PACKETS.items():
        length = HMAC_LENGTH[name]
        recovered = authenticate(packet)
        carried = packet[48 : 48 + length]
        status = "ok" if recovered == carried else "MISMATCH"
        print(f"{name:6s} packet={len(packet)} bytes hmac={recovered.hex()} {status}")


if __name__ == "__main__":
    main()
