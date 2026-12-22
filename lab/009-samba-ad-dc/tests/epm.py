#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Open RPC interfaces over TCP without naming a port, so that the client asks
the endpoint mapper (135), and print the dynamic port each one landed on."""
import os
import subprocess
import sys

from samba.credentials import MUST_USE_KERBEROS, Credentials
from samba.dcerpc import drsuapi, lsa, netlogon, samr
from samba.param import LoadParm

host = sys.argv[1]
lp = LoadParm()
lp.load(os.environ["T"] + "/smb.conf")
creds = Credentials()
creds.guess(lp)
creds.set_kerberos_state(MUST_USE_KERBEROS)
found, keep = [], []
for name, iface in (("drsuapi", drsuapi.drsuapi), ("lsarpc", lsa.lsarpc),
                    ("samr", samr.samr), ("netlogon", netlogon.netlogon)):
    keep.append(iface(f"ncacn_ip_tcp:{host}[seal]", lp, creds))
    out = subprocess.run(["ss", "-Htnp", "state", "established"], capture_output=True, text=True).stdout
    ports = [line.split()[3].rsplit(":", 1)[1] for line in out.splitlines() if f"pid={os.getpid()}," in line]
    new = [p for p in ports if p != "135" and int(p) >= 49152]
    found.append(f"{max(new, default='none')}={name}")
print(" ".join(found))
