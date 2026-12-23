#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2016 # single-quoted commands expand on the VM, not here
# Reproduce every measurement in docs/spikes/009-samba-ad-dc-native-vs-container.md
# from an empty lab. Needs Docker and /dev/kvm on the workstation; everything else
# runs in the runner container. Takes about an hour.
#   run-spike.sh OUTDIR            everything
#   run-spike.sh OUTDIR upgrade    only a fresh lab and the upgrade test (file 11)
set -euo pipefail
cd "$(dirname "$0")"
OUT=$(realpath -m "${1:?usage: $0 OUTDIR}")
mkdir -p "$OUT"
N=10.78.0.11 C=10.78.0.12
play() { ./lab.sh play "$@" 2>&1 | grep -E '^(PLAY RECAP|dc-|client|fatal|failed)' || true; }
on() { local h=$1; shift; ./lab.sh ssh "$h" "$@"; }
# Copy the script over first: piped to "bash -s", a "podman exec -i" inside it
# would read the rest of the script as its own input.
remote() { local h=$1 f=$2; shift 2; ./lab.sh ssh "$h" "cat >/root/${f##*/}" <"$f"; ./lab.sh ssh "$h" bash "/root/${f##*/}" "$@" </dev/null; }
# Like play, plus the name of every task that reported a change.
playc() { ./lab.sh play "$@" 2>&1 | awk '/^TASK \[/{t=$0} /^changed:/{print "  changed: " t} /^PLAY RECAP/{r=1} r && /^(dc-|client)/{print}'; }
ct() { echo "  -> container DC on the $1 network"; play dc-container.yml -e net="$1"; }
fresh() {
  ./lab.sh down >/dev/null 2>&1 || true
  ./lab.sh up | tail -3
  play client.yml; play dc-native.yml; ct host
}

if [ "${2:-}" = upgrade ]; then
  fresh >/dev/null 2>&1
  ./upgrade.sh >"$OUT/11-upgrade.txt" 2>&1
  echo "done: $OUT/11-upgrade.txt"; exit 0
fi

{ echo "== lab"; fresh
  echo "== second run of every playbook (idempotency)"
  playc client.yml; playc dc-native.yml; playc dc-container.yml -e net=host
} >"$OUT/01-deploy.txt" 2>&1
{ echo "== versions"
  for h in dc-native dc-ct client; do echo "$h: $(on $h 'echo "$(. /etc/os-release; echo "$PRETTY_NAME") kernel $(uname -r), / on $(findmnt -no FSTYPE /)"')"; done
  echo "native samba: $(on dc-native 'samba -V')"
  echo "container samba: $(on dc-ct 'podman exec samba-dc samba -V')"
  echo "podman: $(on dc-ct 'podman --version')"
  echo "candidates: $(on dc-native "apt-cache madison samba-ad-dc | awk '{print \$3, \$6}' | tr '\n' ';'")"
} >"$OUT/02-versions.txt" 2>&1

# From here on a failing check is a result to record, not a reason to stop.
set +e

# 1. Protocols, per network mode. Bridge last but one, host last (the one kept).
./check.sh native >"$OUT/03-check-native.txt" 2>&1 || true
./check.sh host >"$OUT/04-check-container-host.txt" 2>&1 || true
{ ct macvlan; ./check.sh macvlan || true
  echo "== the host and its rootless containers next to a macvlan DC"
  remote dc-ct tests/coexist.sh 10.78.0.13 ct.lab.test; } 2>&1 | grep -v '^time=' >"$OUT/05-check-container-macvlan.txt"
{ echo "== the host's ephemeral port range: $(on dc-ct cat /proc/sys/net/ipv4/ip_local_port_range)"
  ct bridge; sleep 10; ./check.sh bridge || true
  echo "== what the DC registered for itself in AD DNS"
  on client "dig +short @$C dc-bridge.ct.lab.test A" || true; } >"$OUT/06-check-container-bridge.txt" 2>&1
ct host >/dev/null; sleep 5

# 2. Privileges a containerised DC needs (one throwaway domain per row).
remote dc-ct tests/cap-matrix.sh localhost/samba-dc:main 2>&1 | grep -vE '^(time=|Copying|Writing manifest|Getting image)' >"$OUT/07-capabilities.txt"
{ echo "== deployed container"
  on dc-ct "podman inspect samba-dc --format 'privileged={{.HostConfig.Privileged}} userns={{.HostConfig.UsernsMode}} network={{.HostConfig.NetworkMode}} apparmor={{.AppArmorProfile}} caps-added={{.HostConfig.CapAdd}}'"
  echo "== where SYSVOL keeps its ACLs"
  on dc-native 'getfattr -d -m - /var/lib/samba/sysvol 2>/dev/null | grep -o "^[a-z]*\.[A-Za-z]*"'
} >>"$OUT/07-capabilities.txt" 2>&1

# 3. Next to spike #4's rootless service containers; port protection.
{ echo "== native"; remote dc-native tests/coexist.sh $N native.lab.test
  echo "== container, host network"; remote dc-ct tests/coexist.sh $C ct.lab.test; } 2>&1 | grep -v '^time=' >"$OUT/08-coexist.txt"
{ on dc-native 'systemctl stop samba-ad-dc'
  remote dc-native tests/gc-ports.sh
  on dc-native 'systemctl start samba-ad-dc'; } >"$OUT/09-gc-ports.txt" 2>&1

# 4. Outage seen by a client.
{ echo "== Debian's unit: $(on dc-native 'grep -E "^Restart" /usr/lib/systemd/system/samba-ad-dc.service || echo "no Restart= line"')"
  echo "== restart";   ./during.sh $N 30 ./lab.sh ssh dc-native systemctl restart samba-ad-dc
                       ./during.sh $C 30 ./lab.sh ssh dc-ct systemctl restart samba-dc
  echo "== kill -9 of the main process (native with the Restart=on-failure drop-in)"
  ./during.sh $N 30 ./lab.sh ssh dc-native 'kill -9 $(systemctl show -p MainPID --value samba-ad-dc)'
  ./during.sh $C 30 ./lab.sh ssh dc-ct 'kill -9 $(podman inspect -f "{{.State.Pid}}" samba-dc)'
  echo "== host reboot"
  ./during.sh $N 120 ./lab.sh ssh dc-native systemctl reboot
  ./during.sh $C 120 ./lab.sh ssh dc-ct systemctl reboot
  sleep 10
  ./check.sh native | tail -1; ./check.sh host | tail -1
} >"$OUT/10-outages.txt" 2>&1

# 5. Upgrades: security update, major version, rollback.
./upgrade.sh >"$OUT/11-upgrade.txt" 2>&1

# 6. Backup and restore, on fresh DCs so the upgrade test does not colour it.
{ echo "== fresh lab"; fresh; } >"$OUT/12-backup-deploy.txt" 2>&1
{ for w in native container; do h=dc-native; [ $w = native ] || h=dc-ct
    for how in cold noxattr samba-tool; do remote $h tests/backup-restore.sh $w $how; done
  done
  echo "== protocol checks right after the samba-tool restores"
  ./check.sh native | grep -E 'FAIL|failed'; ./check.sh host | grep -E 'FAIL|failed'
  echo "== signing socket directory and TLS certificate after the restores"
  on dc-native 'stat -c "  native:    %U:%G %a %n" /var/lib/samba/ntp_signd; echo "  native:    DC $(testparm -s --parameter-name="netbios name" 2>/dev/null), $(openssl x509 -in /var/lib/samba/private/tls/cert.pem -noout -subject)"'
  on dc-ct 'stat -c "  container: %U:%G %a %n" /srv/samba-dc-host/lib/ntp_signd; echo "  container: DC $(podman exec samba-dc testparm -s --parameter-name="netbios name" 2>/dev/null), $(openssl x509 -in /srv/samba-dc-host/lib/private/tls/cert.pem -noout -subject)"'
  echo "== re-running the playbooks (tasks that changed)"
  playc dc-native.yml; playc dc-container.yml -e net=host
  on dc-native 'stat -c "  native:    %U:%G %a %n" /var/lib/samba/ntp_signd'
  on dc-ct 'stat -c "  container: %U:%G %a %n" /srv/samba-dc-host/lib/ntp_signd'
  ./check.sh native | grep -E 'FAIL|failed'; ./check.sh host | grep -E 'FAIL|failed'
  echo "== after letting Samba generate a new TLS certificate for the new DC name"
  on dc-native 'rm /var/lib/samba/private/tls/*.pem; systemctl restart samba-ad-dc'
  on dc-ct 'rm /srv/samba-dc-host/lib/private/tls/*.pem; systemctl restart samba-dc'
  sleep 15
  ./check.sh native | grep -E 'FAIL|failed'; ./check.sh host | grep -E 'FAIL|failed'
} >"$OUT/13-backup-restore.txt" 2>&1

echo "done: $OUT"
