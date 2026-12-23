#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# What the tool refuses, what its health check notices, and a domain creation that is cut off. Uses dcb, rebuilds it.
# shellcheck disable=SC1091,SC2016,SC2154,SC2329
. "$(dirname "$0")/lib.sh"
export LINES_SHOWN=1
echo "# restore refuses"
on dcb 'freehold-dc backup /root/good; for x in damaged other-host; do cp -a /root/good /root/$x; done
  printf x >>/root/damaged/files.tar
  sed -i s/^host=.*/host=dc9/ /root/other-host/info
  cd /root/other-host; sha256sum info files.tar samba-backup-*.tar.bz2 >SHA256SUMS'
expect ok "the backup knows it is the only domain controller" on dcb 'grep -x dcs=1 /root/good/info'
refused "damaged or incomplete" "a damaged backup" on dcb 'freehold-dc restore /root/damaged'
refused "the backup is from 'dc9'" "another host's backup" on dcb 'freehold-dc restore /root/other-host'
refused "already holds a domain" "a good backup over a live domain" on dcb 'freehold-dc restore /root/good'
refused "already holds a domain" "a new domain over a live one" on dcb 'echo Some-Password-1 | freehold-dc new ad.x.lab.test X'
expect ok "the live domain is untouched" on dcb 'freehold-dc health && echo healthy'
echo "# health and the hourly check"
on dcb 'systemctl stop samba-ad-dc'; refused "is not running" "health, with Samba stopped" on dcb 'freehold-dc health | tr "\n" ";"; exit ${PIPESTATUS[0]}'
expect fail "the hourly check fails" on dcb 'systemctl start freehold-dc-check'
expect ok "and leaves alerts in the journal" on dcb 'journalctl -u freehold-dc-check -p err --no-pager -n 3 | grep ALERT'
on dcb 'systemctl start samba-ad-dc'; sleep 5
expect ok "a crash is repaired by systemd" on dcb 'kill -9 $(systemctl show -p MainPID --value samba-ad-dc); for i in $(seq 40); do sleep 0.5; freehold-dc health && break; done >/dev/null; freehold-dc health && echo "healthy again"'
on dcb 'T=/var/lib/samba/private/tls; cp $T/freehold-ca.pem /root/ca-before; openssl x509 -req -in <(openssl req -new -key $T/freehold-key.pem -subj /CN=dcb.ad.beta.lab.test 2>/dev/null) -CA $T/freehold-ca.pem -CAkey $T/freehold-ca-key.pem -days 20 -extfile <(echo subjectAltName=DNS:dcb.ad.beta.lab.test) -out $T/freehold-cert.pem 2>/dev/null; freehold-dc restart'
refused "expires within 30 days" "health, with a certificate that has 20 days left" on dcb 'freehold-dc health'
expect ok "the hourly check renews it, from the same CA" on dcb 'freehold-dc check && cmp /root/ca-before /var/lib/samba/private/tls/freehold-ca.pem'
echo "# creating a domain is cut off"
vms rebuild dcb; vms wait dcb >/dev/null
timeout 100 vms ssh dcb 'systemctl disable -q --now systemd-resolved; echo nameserver 10.80.0.1 >/etc/resolv.lab; ln -sfn /etc/resolv.lab /etc/resolv.conf; apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends samba-ad-dc samba-ad-provision ldb-tools smbclient krb5-user bind9-dnsutils >/dev/null 2>&1; systemctl mask -q --now smbd nmbd winbind; cat >/usr/local/sbin/freehold-dc; chmod 755 /usr/local/sbin/freehold-dc' </repo/ansible/roles/samba_ad/files/freehold-dc
timeout 60 vms ssh dcb 'mkdir /root/two; cat >/root/two/files.tar' </dev/null
refused "has 2 domain controllers" "a backup of a domain with two domain controllers, on an empty host" on dcb 'cd /root/two; printf "host=dcb\ndcs=2\n" >info; sha256sum info files.tar >SHA256SUMS; freehold-dc restore /root/two'
new() { timeout 90 vms ssh dcb "$1 freehold-dc new ad.beta.lab.test BETA" </work/beta.pass; }
expect fail "killed after 4 seconds" new "timeout -s KILL 4"
expect fail "the half-made domain does not count" on dcb 'freehold-dc has-domain'
expect ok "the next run completes it" new ""
expect ok "with the right password for Administrator" bash -c "vms ssh dcb 'systemctl start samba-ad-dc; sleep 8; KRB5_CONFIG=/var/lib/samba/private/krb5.conf kinit Administrator && klist | grep krbtgt' </work/beta.pass"
exit "$failed"
