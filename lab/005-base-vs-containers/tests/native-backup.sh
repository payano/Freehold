#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2154,SC2329  # lib.sh sets failed; functions run through expect and wait_for
# Native component: back up a provisioned DC with restic, wipe it, restore it, check SYSVOL.
. /tests/lib.sh
export RESTIC_PASSWORD; RESTIC_PASSWORD=$(head -c 24 /dev/urandom | base64)
R() { restic -q -r /srv/repo-native "$@"; }
rm -f /etc/samba/smb.conf
# No --adminpass: samba-tool generates a random one. It would be printed, so only failures are shown.
samba-tool domain provision --realm=NATIVE.LAB.TEST --domain=NATIVE --server-role=dc \
  --dns-backend=SAMBA_INTERNAL >/tmp/provision.log 2>&1 || { grep -v -i password /tmp/provision.log | tail; exit 1; }
# Sorted file list: a restore changes the order the directory returns its entries in.
acls() {
  (cd / && find var/lib/samba/sysvol -print0 | sort -z >/tmp/files \
    && xargs -0 getfattr -h -d -m - -e hex </tmp/files && xargs -0 getfacl -n </tmp/files) 2>&1
}
ntacls() { getfattr -R -h -m security.NTACL /var/lib/samba/sysvol 2>/dev/null | grep -c NTACL; }
acls >/tmp/before; n=$(ntacls)
echo "SYSVOL files with security.NTACL before: $n"
expect ok "sysvolcheck before backup" samba-tool ntacl sysvolcheck
expect ok "SYSVOL has NTACLs to lose" test "$n" -gt 0
R init
expect ok "restic backup of /var/lib/samba and /etc/samba" R backup /var/lib/samba /etc/samba
rm -rf /var/lib/samba /etc/samba
expect fail "state is gone" test -e /var/lib/samba/private/sam.ldb
expect ok "restic restore" R restore latest --target /
echo "SYSVOL files with security.NTACL after: $(ntacls)"
acls >/tmp/after
expect ok "NTACLs, POSIX ACLs and owners identical" diff /tmp/before /tmp/after
expect ok "sysvolcheck after restore" samba-tool ntacl sysvolcheck
expect ok "dbcheck after restore" samba-tool dbcheck --cross-ncs
exit "$failed"
