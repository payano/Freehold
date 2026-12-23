#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# When the playbook fails: what is left behind, what it says, and a backup that has errors in it. Rebuilds dcb.
# shellcheck disable=SC1091,SC2016,SC2154,SC2329
. "$(dirname "$0")/lib.sh"
site() { local inv=$1; shift; timeout 600 ansible-playbook -i "$inv/hosts.yml" site.yml --limit customer_beta "$@" 2>&1; }
# show TEXT: the playbook's message from TEXT on, without the JSON around it; the exit code is the playbook's
show() { grep -oE "$1[^\"\\]*" | tail -1; return "${PIPESTATUS[0]}"; }
W=$(mktemp -d /work/failures.XXXX)
play site.yml --limit customer_beta >/dev/null   # guards.sh left a bare domain; the role completes it
echo "# AD open to the internet"
cp -R "$I" "$W/wide"; sed -i 's|client_networks: [^,]*|client_networks: 0.0.0.0/0|' "$W/wide/customers/beta/state.yml"
wide() { site "$W/wide" | show "setting 'client_networks'"; return "${PIPESTATUS[0]}"; }
refused "too much of the internet" "client_networks 0.0.0.0/0" wide
expect ok "the firewall is unchanged" on dcb 'nft list ruleset | grep "dport 389 accept" | grep -c "ip saddr 10.80.0.0/24" | grep -x 2 && [ "$(nft list ruleset | grep -c "dport 389 accept")" = 2 ]'
echo "# a backup of a database with an error"
on dcb 'systemctl stop samba-ad-dc; printf "dn: CN=Domain Admins,CN=Users,DC=ad,DC=beta,DC=lab,DC=test\nchangetype: modify\ndelete: memberOf\n" | ldbmodify -H "/var/lib/samba/private/sam.ldb.d/DC=AD,DC=BETA,DC=LAB,DC=TEST.ldb"; systemctl start samba-ad-dc; sleep 6'
expect ok "the DC works, nothing shows the error" on dcb 'freehold-dc health && echo healthy'
refused "complete and can be restored" "a clean result, because dbcheck finds the error" on dcb 'freehold-dc backup /root/flawed'
mkdir "$W/flawed"; timeout 60 vms ssh dcb 'tar -C /root/flawed -cf - .' </dev/null | tar -C "$W/flawed" -xf -
cp -R "$W/flawed" "$W/damaged"; printf x >>"$W/damaged/files.tar"
echo "# an empty host again"
vms rebuild dcb; vms wait dcb >/dev/null
damaged() { site "$I" -e "samba_ad_restore_from=$W/damaged" | show 'freehold-dc: '; return "${PIPESTATUS[0]}"; }
refused "damaged or incomplete" "a damaged backup, through the playbook" damaged
expect fail "no copy of the backup is left on the host" on dcb 'ls -d /var/lib/freehold/dc-restore'
cp -R "$I" "$W/weak"; (cd "$W/weak" && echo 'samba-administrator: weak' | sops encrypt --filename-override customers/beta/secrets.sops.yml /dev/stdin >"$W/s.new"); mv "$W/s.new" "$W/weak/customers/beta/secrets.sops.yml"
weak() { site "$W/weak" -e samba_ad_new_domain=true | show 'freehold-dc: '; return "${PIPESTATUS[0]}"; }
refused "refused Administrator's password: ERROR" "a weak password, and the reason is shown" weak
echo "# restore the backup that has an error in it"
flawed_all() { site "$I" -e "samba_ad_restore_from=$W/flawed" >"$W/log"; local rc=$?; grep -E 'WARNING|: ok=' "$W/log" | cut -c1-200; return "$rc"; }
expect ok "the restore finishes" flawed_all
expect ok "and warns about the error" grep -c 'WARNING: dbcheck finds errors' "$W/log"
expect fail "no copy of the backup is left on the host" on dcb 'ls -d /var/lib/freehold/dc-restore'
on dcb 'samba-tool dbcheck --cross-ncs --fix --yes >/dev/null'
expect ok "the command in the manual repairs it" on dcb 'samba-tool dbcheck --cross-ncs | grep "(0 errors)"'
LINES_SHOWN=1 expect ok "all protocol checks" protocols dcb
exit "$failed"
