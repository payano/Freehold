#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""MS-SNTP: ask DC for signed time as machine account RID and verify the MAC.

usage: ntp_signed.py DC_IP RID   (the account's password on stdin)
"""
import hashlib
import socket
import struct
import sys

from samba.crypto import md4_hash_blob

ip, rid = sys.argv[1], int(sys.argv[2])
nt_hash = bytes(md4_hash_blob(sys.stdin.read().strip().encode("utf-16-le")))
query = b"\xdb" + b"\0" * 39 + struct.pack(">II", 0x12345678, 1) + struct.pack("<I", rid) + b"\0" * 16
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(3)
s.sendto(query, (ip, 123))
try:
    reply = s.recv(200)
except OSError as e:
    sys.exit(f"no reply ({e})")
if len(reply) != 68:
    sys.exit(f"unsigned reply ({len(reply)} bytes)")
if reply[52:] != hashlib.md5(nt_hash + reply[:48]).digest():
    sys.exit("signature does not match")
print(f"68-byte reply, signature verified, stratum {reply[1]}")
