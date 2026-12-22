#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Ask a DC for its LDAP rootDSE and SYSVOL/KDC ports every 0.1 s and report outages.

usage: probe.py DC_IP SECONDS
"""
import socket
import sys
import time

ip, secs = sys.argv[1], float(sys.argv[2])
# LDAPv3 search, base "", scope base, filter (objectClass=*)
ROOTDSE = bytes.fromhex("30250201016320" "0400" "0a0100" "0a0100" "020100" "020100" "010100") + b"\x87\x0bobjectClass" + b"\x30\x00"


def up():
    try:
        with socket.create_connection((ip, 389), 0.5) as s:
            s.settimeout(1)
            s.sendall(ROOTDSE)
            if not s.recv(64):
                return False
        for port in (88, 445):
            socket.create_connection((ip, port), 0.5).close()
        return True
    except OSError:
        return False


start = time.time()
state, since, outages = True, start, []
n = 0
while time.time() - start < secs:
    now, ok = time.time(), up()
    n += 1
    if ok != state:
        if ok:
            outages.append(now - since)
        state, since = ok, now
    time.sleep(0.1)
if not state:
    outages.append(time.time() - since)
print(f"{n} probes, {len(outages)} outage(s): " + (", ".join(f"{o:.1f} s" for o in outages) or "none")
      + ("" if state else " (STILL DOWN)"))
