#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2016 # single-quoted commands expand on the VM, not here
# Upgrade both DCs and measure the outage seen by the client:
#   1. security update (4.22.x deb13u1 to the current one)
#   2. next major version (trixie-backports)
#   3. roll back to 4.22 on the state the newer version has written
set -uo pipefail
cd "$(dirname "$0")" || exit 1
N=10.78.0.11 C=10.78.0.12
nver() { ./lab.sh ssh dc-native "dpkg-query -W -f '\${Version}\n' samba-ad-dc; samba -V"; }
cver() { ./lab.sh ssh dc-ct "podman exec samba-dc sh -c \"dpkg-query -W -f '\\\${Version}\n' samba-ad-dc; samba -V\""; }
marker() { ./lab.sh ssh dc-native 'samba-tool user list | grep -c ^mark'; }
# sysvolcheck first, on the state the upgrade left: check.sh creates a GPO over
# the network, which sysvolcheck reports on both variants, so reset after it.
verify() { sleep 3
  case $1 in native) dc() { ./lab.sh ssh dc-native "$(printf "%q " "$@")"; } ;; *) dc() { ./lab.sh ssh dc-ct "podman exec samba-dc $(printf "%q " "$@")"; } ;; esac
  dc sh -c 'samba-tool ntacl sysvolcheck >/dev/null 2>&1 && echo "sysvolcheck after upgrade: ok" || echo "sysvolcheck after upgrade: FAILED"'
  dc sh -c 'echo "  default policy ACL on disk: $(samba-tool ntacl get --as-sddl /var/lib/samba/sysvol/*/Policies/{31B2F340-016D-11D2-945F-00C04FB984F9})"'
  ./check.sh "$1" | grep -E 'FAIL|failed'
  dc sh -c 'samba-tool ntacl sysvolreset >/dev/null 2>&1; samba-tool ntacl sysvolcheck >/dev/null 2>&1 && echo "sysvolcheck after sysvolreset: ok"
    echo "  default policy ACL after reset: $(samba-tool ntacl get --as-sddl /var/lib/samba/sysvol/*/Policies/{31B2F340-016D-11D2-945F-00C04FB984F9})"
    samba-tool dbcheck --cross-ncs 2>&1 | tail -1'; }
pin() { ./lab.sh ssh dc-native "cat >/etc/apt/preferences.d/samba.pref; apt-get update -qq" <"container/apt/samba-$1.pref"; }

echo "== before: start from clean SYSVOL ACLs (earlier checks created GPOs over the network)"
for v in native host; do case $v in native) d=dc-native; x= ;; *) d=dc-ct; x="podman exec samba-dc" ;; esac
  ./lab.sh ssh "$d" "$x samba-tool ntacl sysvolreset >/dev/null 2>&1; $x samba-tool ntacl sysvolcheck >/dev/null 2>&1 && echo '$v: sysvolcheck ok'"; done
nver; cver
echo "== native: security update by unattended-upgrades (Debian's default origins)"
./lab.sh ssh dc-native 'DEBIAN_FRONTEND=noninteractive apt-get install -yqq unattended-upgrades >/dev/null 2>&1; systemctl stop unattended-upgrades'
pin security
./during.sh $N 100 ./lab.sh ssh dc-native 'unattended-upgrade -v >/root/uu.log 2>&1'
./lab.sh ssh dc-native 'grep -E "Packages that will be upgraded" /root/uu.log | cut -c1-160'
nver; verify native
echo "== container: rebuild the image with the security update, replace the container"
./during.sh $C 100 ./lab.sh play dc-container.yml -e net=host -e samba_suite=security
cver; verify host

echo "== native: major upgrade from backports"
./during.sh $N 100 ./lab.sh play dc-native.yml -e samba_suite=backports
nver; verify native
echo "== container: major upgrade, new image"
./during.sh $C 120 ./lab.sh play dc-container.yml -e net=host -e samba_suite=backports
cver; verify host

echo "== container: roll back to the 4.22 image on the upgraded state"
./during.sh $C 60 ./lab.sh play dc-container.yml -e net=host -e samba_suite=security
cver; ./lab.sh ssh dc-ct 'systemctl is-active samba-dc; journalctl -u samba-dc --since -1min --no-pager | grep -iE "fatal|panic|unsupported|incompatible" | head -5'; verify host
echo "== native: roll back to 4.22 packages on the upgraded state"
pin security
./during.sh $N 60 ./lab.sh ssh dc-native 'DEBIAN_FRONTEND=noninteractive apt-get install -yq --allow-downgrades $(dpkg-query -W -f "\${source:Package} \${Package}\n" | sed -n "s/^samba //p" | sed "s#\$#/trixie-security#") >/root/down.log 2>&1'
./lab.sh ssh dc-native 'tail -3 /root/down.log | cut -c1-300; systemctl is-active samba-ad-dc'
nver; verify native
