#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Back up a running VM's disk the way Proxmox VE does in snapshot mode: freeze the
file systems through the guest agent, start a QEMU backup job, thaw, let it finish.

  qmp.py DIR/VM TARGET.qcow2      DIR/VM.qmp and DIR/VM.qga are the sockets
"""
import json
import socket
import sys
import time


class Channel:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(60)
        self.sock.connect(path)
        self.file = self.sock.makefile("rw")

    def call(self, name, **arguments):
        self.file.write(json.dumps({"execute": name, "arguments": arguments}) + "\n")
        self.file.flush()
        while True:
            reply = json.loads(self.file.readline())
            if "error" in reply:
                sys.exit(f"{name}: {reply['error']['desc']}")
            if "return" in reply:
                return reply["return"]


vm, target = sys.argv[1:3]
qga = Channel(vm + ".qga")
qmp = Channel(vm + ".qmp")
qmp.file.readline()
qmp.call("qmp_capabilities")
qga.call("guest-ping")
start = time.monotonic()
frozen = qga.call("guest-fsfreeze-freeze")
try:
    qmp.call("drive-backup", device="disk0", target=target, format="qcow2", sync="full", **{"job-id": "backup"})
finally:
    qga.call("guest-fsfreeze-thaw")
print(f"file systems frozen: {frozen}, for {time.monotonic() - start:.2f} s")
while any(j["device"] == "backup" for j in qmp.call("query-block-jobs")):
    time.sleep(0.2)
print(f"backup finished after {time.monotonic() - start:.0f} s")
