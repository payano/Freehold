#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# On a DC host: back the domain up in three ways, destroy it, restore it.
#   backup-restore.sh native|container cold|noxattr|samba-tool
# cold:       stop, tar with xattrs and ACLs, start. Restored in place.
# noxattr:    the same, by a tool that does not know about xattrs.
# samba-tool: 'domain backup offline' while running. Restored under a new DC name.
set -uo pipefail
WHERE=$1 HOW=$2 B=/root/backup
case $WHERE in
  native) UNIT=samba-ad-dc LIB=/var/lib/samba ETC=/etc/samba; dc() { "$@"; } ;;
  container) UNIT=samba-dc LIB=/srv/samba-dc-host/lib ETC=/srv/samba-dc-host/etc; dc() { podman exec -i samba-dc "$@"; } ;;
esac
once() { # run a tool while the DC is stopped, with the same view of the state
  if [ "$WHERE" = native ]; then "$@"; else
    podman run --rm -i --network host --hostname "$(podman_host)" --cap-add SYS_ADMIN -v "$LIB:/var/lib/samba" -v "$ETC:/etc/samba" \
      -v "$B:$B" --entrypoint "$1" "$(sed -n 's/^Image=//p' /etc/containers/systemd/samba-dc.container)" "${@:2}"; fi
}
podman_host() { sed -n 's/^HostName=//p' /etc/containers/systemd/samba-dc.container; }
secs() { local s; s=$(date +%s.%N); "$@"; local rc=$?; printf '  %-46s %.1f s\n' "$LABEL" "$(echo "$(date +%s.%N) $s" | awk '{print $1-$2}')"; return $rc; }
wait_up() { for _ in $(seq 100); do [ -n "$(ss -Hltn 'sport = :636')" ] && return; sleep 0.2; done; echo "  DC DID NOT COME UP"; }
start() { systemctl start "$UNIT"; wait_up; }
state() {
  echo "  $1: $(dc samba-tool user list | grep -c '^mark') marker user, $(dc samba-tool gpo listall | grep -c '^GPO ') GPOs," \
    "sysvolcheck $(dc samba-tool ntacl sysvolcheck >/tmp/sv 2>&1 && echo ok || echo "FAILED ($(grep -oE 'ERROR.*' /tmp/sv | tail -1 | cut -c1-150))")," \
    "dbcheck: $(dc samba-tool dbcheck --cross-ncs 2>&1 | tail -1)"
}
wipe() { systemctl stop "$UNIT"; rm -rf "${LIB:?}"/* "${ETC:?}"/*; }

echo "== $WHERE, $HOW"
rm -rf "$B"; mkdir -p "$B"
dc samba-tool user create "mark$RANDOM" "Mark-$(od -An -N8 -tx8 /dev/urandom | tr -d ' ')-Aa1" >/dev/null 2>&1
# Creating a GPO over the network leaves an ACL that sysvolcheck reports
# (same on both variants); normalise it so that 'before' is clean.
dc samba-tool ntacl sysvolreset >/dev/null 2>&1
state before
case $HOW in
  cold|noxattr)
    X=(--xattrs '--xattrs-include=*' --acls); [ "$HOW" = cold ] || X=()
    LABEL="stop"; secs systemctl stop "$UNIT"
    LABEL="tar ($HOW)"; secs tar "${X[@]}" --numeric-owner --exclude='*/ntp_signd/socket' -C / -cf "$B/dc.tar" "${LIB#/}" "${ETC#/}" 2>/dev/null
    LABEL="start until LDAPS answers"; secs start
    wipe; echo "  wiped: $(find "$LIB" "$ETC" -type f | wc -l) files left"
    restore() { tar "${X[@]}" --numeric-owner -C / -xf "$B/dc.tar" && start; }
    LABEL="restore until LDAPS answers"; secs restore ;;
  samba-tool)
    if [ "$WHERE" = container ]; then dc mkdir -p "/var/lib/samba/bk"; T=/var/lib/samba/bk; else T=$B; fi
    LABEL="domain backup offline (DC running)"
    secs dc samba-tool domain backup offline --targetdir="$T" >"$B/log" 2>&1 || tail -3 "$B/log"
    grep "$LABEL" "$B/log"
    [ "$WHERE" = native ] || { mv "$LIB"/bk/* "$B/"; rmdir "$LIB/bk"; }
    find "$B" -maxdepth 1 -name '*.tar*' -printf '  %f %s bytes\n'
    F=$(ls "$B"/*.tar.*) || { echo "  no backup file, nothing destroyed"; exit 1; }
    OLD=$(dc testparm -s --parameter-name='netbios name' 2>/dev/null); wipe
    out=$(once samba-tool domain backup restore --backup-file="$F" --newservername="$OLD" --targetdir="$B/r0" 2>&1) \
      && echo "  restore as $OLD (the old name): works" || echo "  restore as $OLD (the old name): FAILS: $(grep -E 'Error|ERROR|exists' <<<"$out" | tail -1 | cut -c1-160)"
    NEW=DC-R$RANDOM
    restore() {
      once samba-tool domain backup restore --backup-file="$F" --newservername="$NEW" --targetdir="$B/r" >"$B/log" 2>&1 || { tail -3 "$B/log"; return 1; }
      cp -a "$B/r/." "$LIB/"; mv "$LIB/etc/smb.conf" "$ETC/smb.conf"; rm -r "${LIB:?}/etc"
      sed -i "s#$B/r/state#/var/lib/samba#; s#$B/r#/var/lib/samba#" "$ETC/smb.conf"
      [ "$WHERE" = native ] || { sed -i "s/^HostName=.*/HostName=${NEW,,}/" /etc/containers/systemd/samba-dc.container; systemctl daemon-reload; }
      [ ! -d "$LIB/state" ] || { cp -a "$LIB/state/." "$LIB/"; rm -rf "$LIB/state"; }
      start
    }
    LABEL="restore as $NEW until LDAPS answers"; secs restore ;;
esac
state after
