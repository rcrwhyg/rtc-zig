#!/usr/bin/env python3
"""Independent vectors for the DTLS 1.2 key schedule in src/rtc/dtls.zig.

Only the Python standard library is used. The expected values embedded in
the Zig tests come from this script, so the key schedule is checked against
an outside implementation rather than against itself.

    python tools/dtls_vectors.py

The AES-128-GCM record vector is produced by Node (no third-party Python
package is needed). It encrypts the four bytes "dtls" with

    key       000102030405060708090a0b0c0d0e0f
    salt iv   a0a1a2a3
    epoch 1, sequence 42, content type 22, version fefd

    node -e "const c=require('crypto');
      const key=Buffer.from('000102030405060708090a0b0c0d0e0f','hex');
      const salt=Buffer.from('a0a1a2a3','hex');
      const exp=Buffer.from('000100000000002a','hex');
      const nonce=Buffer.concat([salt,exp]);
      const aad=Buffer.concat([exp,Buffer.from([22]),
        Buffer.from('fefd','hex'),Buffer.from([0,4])]);
      const ci=c.createCipheriv('aes-128-gcm',key,nonce);ci.setAAD(aad);
      const ct=Buffer.concat([ci.update(Buffer.from('dtls')),ci.final()]);
      console.log(ct.toString('hex'),ci.getAuthTag().toString('hex'));"

The X25519 vector in the tests is RFC 7748 section 6.1.
"""

import hashlib
import hmac

CLIENT_RANDOM = bytes.fromhex("00112233445566778899aabbccddeeff" * 2)
SERVER_RANDOM = bytes.fromhex("ffeeddccbbaa99887766554433221100" * 2)
PRE_MASTER = bytes(range(32))
TRANSCRIPT = b"transcript"


def p_hash(secret: bytes, seed: bytes, length: int) -> bytes:
    out = b""
    a = hmac.new(secret, seed, hashlib.sha256).digest()
    while len(out) < length:
        out += hmac.new(secret, a + seed, hashlib.sha256).digest()
        a = hmac.new(secret, a, hashlib.sha256).digest()
    return out[:length]


def prf(secret: bytes, label: bytes, seed: bytes, length: int) -> bytes:
    return p_hash(secret, label + seed, length)


def main() -> None:
    master = prf(PRE_MASTER, b"master secret", CLIENT_RANDOM + SERVER_RANDOM, 48)
    key_block = prf(master, b"key expansion", SERVER_RANDOM + CLIENT_RANDOM, 40)
    transcript_hash = hashlib.sha256(TRANSCRIPT).digest()
    client_finished = prf(master, b"client finished", transcript_hash, 12)
    server_finished = prf(master, b"server finished", transcript_hash, 12)

    print("pre-master   ", PRE_MASTER.hex())
    print("master secret", master.hex())
    print("client key   ", key_block[0:16].hex())
    print("server key   ", key_block[16:32].hex())
    print("client iv    ", key_block[32:36].hex())
    print("server iv    ", key_block[36:40].hex())
    print("client fin   ", client_finished.hex())
    print("server fin   ", server_finished.hex())


if __name__ == "__main__":
    main()
