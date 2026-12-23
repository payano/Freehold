#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""On a DC: a small organisation's worth of data. 1000 users, 50 groups, 40 MB in SYSVOL."""
import os
import secrets

from samba.auth import system_session
from samba.param import LoadParm
from samba.samdb import SamDB

lp = LoadParm()
lp.load_default()
db = SamDB(url="/var/lib/samba/private/sam.ldb", session_info=system_session(), lp=lp)
db.transaction_start()
for g in range(50):
    db.newgroup(f"team{g:02}")
for u in range(1000):
    db.newuser(f"user{u:04}", f"Pw-{secrets.token_hex(8)}-Aa1", givenname=f"First{u}", surname=f"Last{u}")
db.transaction_commit()
for g in range(50):
    db.add_remove_group_members(f"team{g:02}", [f"user{u:04}" for u in range(g * 20, g * 20 + 20)], add_members_operation=True)
scripts = f"/var/lib/samba/sysvol/{lp.get('realm').lower()}/scripts"
for i in range(40):
    with open(f"{scripts}/installer{i:02}.bin", "wb") as f:
        f.write(os.urandom(1024 * 1024))
print("1000 users, 50 groups, 40 MB in SYSVOL")
