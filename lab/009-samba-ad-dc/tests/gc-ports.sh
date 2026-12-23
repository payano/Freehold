#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# On a DC host, with samba stopped: can the unprivileged service account bind
# the Global Catalog and dynamic RPC ports, and does SocketBindDeny= stop it?
set -uo pipefail
U=$(id -u freehold)
bind() {
  for p in 389 3268 3269 49153 8080; do
    printf '%s ' "$p"
    (cd / && systemd-run -q --user -M freehold@ --wait --pipe python3 -c "
import socket
s = socket.socket()
try:
    s.bind(('0.0.0.0', $p)); print('bind allowed', end='; ')
except OSError as e:
    print('refused:', e.strerror, end='; ')") </dev/null
  done; echo
}
D=/etc/systemd/system/user-.slice.d/50-freehold-dc-ports.conf
# The filter sits on the user's slice, so stop the whole slice for each change.
reslice() { systemctl daemon-reload; systemctl stop "user-$U.slice"; systemctl start "user@$U"; }
rm -f "$D"; reslice
echo "default:         $(bind)"
mkdir -p "${D%/*}"
printf '# Only the DC may own the Global Catalog and dynamic RPC ports.\n[Slice]\nSocketBindDeny=tcp:3268-3269\nSocketBindDeny=tcp:49152-65535\n' >"$D"
reslice
echo "SocketBindDeny:  $(bind)"
run() { (cd / && systemd-run -q --user -M freehold@ --wait --pipe "$@") </dev/null 2>&1; }
IMG=docker.io/library/debian:trixie-slim
for p in 3268 8080; do
  out=$(run podman run -d --rm --name pub --network proxy -p "$p:80" "$IMG" sleep 60 | tail -1 | cut -c1-200)
  echo "rootless podman publishing $p: $(ss -Hltnp "sport = :$p" | awk '{print "LISTENING", $4, $6}') $out"
  run podman rm -f -t0 pub >/dev/null
done
echo "outgoing connection from the service account: $(run bash -c 'timeout 5 bash -c "exec 3<>/dev/tcp/10.78.0.1/53" && echo works')"
