#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2016 # single-quoted commands expand on the VM, not here
# On dc-ct: which privileges does a containerised DC need? Provisions a
# throwaway domain per row, checks SYSVOL ACLs and whether samba stays up.
#   cap-matrix.sh IMAGE
set -uo pipefail
IMG=$1
ROOTLESS=(runuser -u probe -- env HOME=/home/probe USER=probe LOGNAME=probe)
row() {
  local name=$1 user=$2; shift 2
  local run=(podman) out rc
  [ "$user" = root ] || run=("${ROOTLESS[@]}" podman)
  out=$(cd / && "${run[@]}" run --rm --timeout 120 --network none --hostname dc1 --entrypoint sh "$@" "$IMG" -c '
    samba-tool domain provision --realm=PROBE.TEST --domain=PROBE --server-role=dc --dns-backend=SAMBA_INTERNAL \
      --host-ip=127.0.0.1 --adminpass="Probe-$(od -An -N8 -tx8 /dev/urandom | tr -d " ")-Aa1" $OPTS >/tmp/p 2>&1 \
      || { echo "PROVISION FAILED: $(grep -E "ERROR|Error|denied|not permitted" /tmp/p | tail -1)"; exit 1; }
    samba-tool ntacl sysvolcheck >/tmp/c 2>&1 && c=ok || c="FAILED: $(grep -E "ERROR|denied|not permitted" /tmp/c | tail -1)"
    samba --foreground --no-process-group --debug-stdout >/tmp/s 2>&1 </dev/null & p=$!
    sleep 15; kill -0 $p 2>/dev/null && s="stays up" || { wait $p; s="exits ($?)"; }
    echo "provision ok | sysvolcheck $c | samba $s | $(grep -ciE "not permitted|permission denied|ACCESS_DENIED" /tmp/s) permission errors in log"' 2>&1)
  rc=$?
  # Podman's cgroup warnings for a user without a login session are noise here.
  printf '%-52s %s\n' "$name" "$(grep -v '^time=' <<<"$out" | tail -1 | cut -c1-330)"
  return $rc
}
useradd -m probe 2>/dev/null
loginctl enable-linger probe
until [ -S "/run/user/$(id -u probe)/bus" ]; do sleep 1; done
ROOTLESS+=("XDG_RUNTIME_DIR=/run/user/$(id -u probe)")
podman save "$IMG" -o /tmp/img.tar && chmod 644 /tmp/img.tar
(cd / && "${ROOTLESS[@]}" podman load -q -i /tmp/img.tar >/dev/null 2>/tmp/load.err) || { cat /tmp/load.err; exit 1; }
rm /tmp/img.tar
V=(-v /var/lib/samba) # a real volume (ext4), not the overlay layer
echo "default podman capabilities: $(podman run --rm --entrypoint sh "$IMG" -c 'grep CapEff /proc/self/status')"
row "rootful, default capabilities" root "${V[@]}" -e OPTS=
row "rootful, + SYS_ADMIN" root "${V[@]}" -e OPTS= --cap-add SYS_ADMIN
row "rootful, + SYS_ADMIN, no-new-privileges" root "${V[@]}" -e OPTS= --cap-add SYS_ADMIN --security-opt no-new-privileges
row "rootful, --privileged" root "${V[@]}" -e OPTS= --privileged
row "rootful, NTACL in user.* xattr (non-default)" root "${V[@]}" -e "OPTS=--option=acl_xattr:security_acl_name=user.NTACL"
row "rootful, user namespace of 5M IDs, + SYS_ADMIN" root "${V[@]}" -e OPTS= --cap-add SYS_ADMIN --uidmap 0:20000000:5000000 --gidmap 0:20000000:5000000
row "rootless, default subuid range" probe "${V[@]}" -e OPTS=
row "rootless, --privileged" probe "${V[@]}" -e OPTS= --privileged
row "rootless, NTACL in user.* xattr" probe "${V[@]}" -e "OPTS=--option=acl_xattr:security_acl_name=user.NTACL"
row "rootless, xattrs in a tdb file (posix:eadb)" probe "${V[@]}" -e "OPTS=--option=posix:eadb=/var/lib/samba/private/eadb.tdb"
usermod --add-subuids 1000000-6000000 --add-subgids 1000000-6000000 probe
(cd / && "${ROOTLESS[@]}" podman system migrate)
row "rootless, 5M subuids" probe "${V[@]}" -e OPTS=
row "rootless, 5M subuids, NTACL in user.* xattr" probe "${V[@]}" -e "OPTS=--option=acl_xattr:security_acl_name=user.NTACL"
loginctl disable-linger probe
loginctl terminate-user probe
sleep 3
userdel -rf probe 2>/dev/null
true
