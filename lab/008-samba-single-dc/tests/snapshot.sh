#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Back up dcb's whole disk while users are being created, go on, then go back to it.
# shellcheck disable=SC1091,SC2016,SC2154
. "$(dirname "$0")/lib.sh"
on dcb 'DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qemu-guest-agent >/dev/null 2>&1; systemctl start qemu-guest-agent; systemctl is-active qemu-guest-agent'
on dcb 'cat >/root/w.py; :' ; timeout 20 vms ssh dcb 'cat >/root/w.py' <<'P'
import secrets, time
from samba.auth import system_session
from samba.param import LoadParm
from samba.samdb import SamDB
lp = LoadParm(); lp.load_default()
db = SamDB(url="/var/lib/samba/private/sam.ldb", session_info=system_session(), lp=lp)
end, n = time.time() + 40, 0
while time.time() < end:
    db.newuser(f"load{n:05}", f"Pw-{secrets.token_hex(8)}-Aa1"); n += 1
    print(n, flush=True)
P
on dcb 'nohup python3 /root/w.py >/root/w.log 2>&1 & sleep 5; echo "users written so far: $(tail -1 /root/w.log)"'
expect ok "snapshot backup while users are written" vms snapshot dcb /work/dcb-backup.qcow2
sleep 2; on dcb 'pkill -f w.py; echo "users written when it was finished: $(tail -1 /root/w.log)"'
stat -c %s /work/dcb-backup.qcow2 | awk '{printf "    %.1f GB\n", $1/1e9}'
s=$(now); vms revert dcb /work/dcb-backup.qcow2
expect ok "the DC answers again" wait_for on dcb 'freehold-dc health'; echo "    $(since "$s") s after the restore began"
expect ok "users in the restored database" on dcb 'samba-tool user list | grep -c ^load'
expect ok "dbcheck" on dcb 'samba-tool dbcheck --cross-ncs | grep "(0 errors)"'
expect ok "all protocol checks" protocols dcb
exit "$failed"
