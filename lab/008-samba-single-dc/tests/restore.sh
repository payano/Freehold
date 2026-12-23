#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Lose dc1 completely and rebuild it from an empty Debian VM and the backup, with a stopwatch.
# shellcheck disable=SC1091,SC2016,SC2154,SC2329
. "$(dirname "$0")/lib.sh"
B=/work/offsite; mkdir -p "$B"; B=$(mktemp -d "$B/XXXXXX")
login() { timeout 60 vms ssh client "sss_cache -E; pamtester login $1 authenticate" <"${2:-/work/user.pass}"; }
facts() { on dc1 'echo "$(ldbsearch -H /var/lib/samba/private/sam.ldb -s base objectSid | grep objectSid:) users=$(samba-tool user list | wc -l) groups=$(samba-tool group list | wc -l) gpos=$(samba-tool gpo listall | grep -c "^GPO ") sysvol=$(cd /var/lib/samba/sysvol; find . -type f -exec sha256sum {} + | sort | sha256sum | cut -c1-16) ca=$(openssl x509 -in /var/lib/samba/private/tls/freehold-ca.pem -noout -fingerprint | cut -d= -f2 | cut -c1-23)"'; }
trust() { on client 'kinit -k "CLIENT\$" && adcli testjoin'; }
secret() { on client 'rm -f /tmp/m; klist -k | tail -1 | awk "{print \"machine password version \" \$1}"'; }
echo "# backup"
on dc1 'samba-tool ntacl sysvolreset'
before=$(facts); echo "    $before"
s=$(now); expect ok "freehold-dc backup" on dc1 'freehold-dc backup /root/b'; echo "    took $(since "$s") s"
on dc1 'journalctl -u samba-ad-dc --since -1min -o short-unix --no-pager | grep -E "Stopping|Started" | tail -2 | awk "{t[NR]=\$1} END{printf \"    Samba was away for %.1f s\n\", t[2]-t[1]}"; cd /root/b; cat info | tr "\n" " "; echo; ls -l | awk "NR>1{print \"    \" \$5, \$9}"'
timeout 100 vms ssh dc1 'tar -C /root/b -cf - .' </dev/null | tar -C "$B" -xf -
echo "# changes after the backup, which a restore cannot bring back"
expect ok "the client is trusted" trust; secret
expect ok "the client changes its machine password, as Windows does every 30 days" on client 'adcli update --computer-password-lifetime=0'; secret
printf '%s\n%s\n' "$(cat /work/user.pass)" "$(cat /work/user.pass)" | timeout 60 vms ssh dc1 'setsid samba-tool user create late' 2>/dev/null
echo "# disaster: the VM and its disk are gone"
t0=$(now); step() { echo "    $(printf '%6.0f' "$(since "$t0")") s  $1"; }
vms rebuild dc1; vms wait dc1 >/dev/null; step "empty Debian VM answers on SSH"
expect ok "site.yml with the backup" bash -c ". $HERE/tests/lib.sh; play site.yml --limit customer_alfa -e samba_ad_restore_from=$B | tail -2; exit \${PIPESTATUS[0]}"
step "playbook finished, the DC's own health check passes"
after=$(facts)
expect ok "SYSVOL permissions are intact" on dc1 'samba-tool ntacl sysvolcheck && echo ok'
s=$(now)
expect ok "all protocol checks from the client" protocols dc1; echo "    took $(since "$s") s"
echo "# the same domain?"; echo "    $after"
for k in 'objectSid: ' users= groups= gpos= sysvol= ca=; do expect ok "same ${k%[=:]*}" test "$(grep -oE "${k}[^ ]+" <<<"$before")" = "$(grep -oE "${k}[^ ]+" <<<"$after")"; done
expect fail "the user made after the backup is gone" on dc1 'samba-tool user show late'
expect ok "dbcheck" on dc1 'samba-tool dbcheck --cross-ncs | grep "(0 errors)"'
expect ok "a user logs in, checked by the DC" bash -c ". $HERE/tests/lib.sh; timeout 30 vms ssh client 'kinit anna' </work/user.pass"
echo "# the computer that changed its password after the backup"
expect fail "it is no longer trusted" trust
expect ok "its users still log in with cached passwords" login anna
timeout 60 vms ssh client 'adcli join --stdin-password --domain ad.alfa.lab.test --computer-name CLIENT --host-fqdn client.ad.alfa.lab.test --service-name host >/dev/null; systemctl restart sssd' </work/alfa.pass
expect ok "joining it again repairs it" trust
expect ok "a user who never logged in here can log in, so the client is online again" wait_for login bo
exit "$failed"
