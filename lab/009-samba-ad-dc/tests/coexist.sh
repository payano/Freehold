#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2016 # single-quoted commands expand on the VM, not here
# On a DC host: can the host and a rootless service container (the platform
# from spike #4) reach the DC, and can the service account take its ports?
#   coexist.sh DC_IP REALM
set -uo pipefail
IP=$1 REALM=$2
if ! id freehold >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get install -yqq podman uidmap passt aardvark-dns nftables catatonit dbus-user-session dnsutils >/dev/null 2>&1
  useradd -m freehold; loginctl enable-linger freehold
fi
U=$(id -u freehold)
until [ -S "/run/user/$U/bus" ]; do sleep 1; done
as() { (cd / && runuser -u freehold -- env HOME=/home/freehold USER=freehold LOGNAME=freehold XDG_RUNTIME_DIR="/run/user/$U" "$@"); }
as podman network create --ignore proxy >/dev/null
as podman pull -q docker.io/library/debian:trixie-slim >/dev/null
probe='for t in "$1/53" "$1/88" "$1/389" "$1/445"; do timeout 3 bash -c "exec 3<>/dev/tcp/$t" 2>/dev/null && r=ok || r=NO; printf "%s %s  " "${t#*/}" $r; done; echo'
echo "host itself -> $IP:                              $(bash -c "$probe" _ "$IP")"
echo "rootless container (bridge) -> $IP:              $(as podman run --rm --network proxy debian:trixie-slim bash -c "$probe" _ "$IP")"
echo "rootless container -> host.containers.internal:       $(as podman run --rm --network proxy debian:trixie-slim bash -c "$probe" _ host.containers.internal)"
DC=$(dig +short "@$IP" +time=2 +tries=1 "_ldap._tcp.$REALM" SRV | grep "$REALM" | awk '{print $4}' | sed 's/\.$//')
[ -n "$DC" ] || DC=dc-macvlan.$REALM
echo "rootless container resolves $DC to: $(as podman run --rm --network proxy --dns "$IP" debian:trixie-slim getent hosts "$DC" || echo nothing)"
echo "same, with --add-host $DC:host-gateway: $(as podman run --rm --network proxy --add-host "$DC:host-gateway" debian:trixie-slim bash -c "$probe" _ "$DC")"
echo "aardvark-dns listeners next to the DC: $(ss -Hlnup sport = :53 | grep -c aardvark) in the host network namespace"
