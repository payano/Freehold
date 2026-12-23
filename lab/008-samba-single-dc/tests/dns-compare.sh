#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# The same DC with Samba's internal DNS, then with BIND9_DLZ, then switched back.
# shellcheck disable=SC1091,SC2154
. "$(dirname "$0")/lib.sh"
remote() { local f=$1; shift; timeout 150 vms ssh dcb bash -s -- "$@" <"$HERE/tests/$f"; }
remote dns.sh internal
echo "== switch to BIND9_DLZ"; remote bind.sh on
remote dns.sh bind
LINES_SHOWN=1 expect ok "all protocol checks with BIND" protocols dcb
LINES_SHOWN=1 expect ok "freehold-dc backup with BIND" on dcb 'freehold-dc backup /root/backup-bind && ls /root/backup-bind | wc -l'
on dcb systemctl stop named
LINES_SHOWN=1 expect fail "protocol checks when only named has stopped" protocols dcb
on dcb systemctl start named
echo "== switch back to the internal DNS"; remote bind.sh off
LINES_SHOWN=1 expect ok "all protocol checks after switching back" protocols dcb
exit "$failed"
