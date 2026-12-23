#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# On a DC built by the role: switch the DNS backend.   bind.sh on|off
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
if [ "$1" = on ]; then
  apt-get install -y -qq --no-install-recommends bind9 >/dev/null 2>&1
  systemctl stop samba-ad-dc named
  samba_upgradedns --dns-backend=BIND9_DLZ | tail -1
  V=$(named -v | grep -oE '9\.[0-9]+' | head -1); echo "BIND $V; module: $(grep -E "^[^#]*dlz_bind9" /var/lib/samba/bind-dns/named.conf | tr -d ' ')"
  cat >/etc/bind/named.conf.options <<C
options {
  directory "/var/cache/bind";
  forwarders { 10.80.0.1; };
  allow-query { 127.0.0.0/8; 10.80.0.0/24; };
  allow-recursion { 127.0.0.0/8; 10.80.0.0/24; };
  allow-transfer { none; };
  dnssec-validation auto;
  tkey-gssapi-keytab "/var/lib/samba/bind-dns/dns.keytab";
  minimal-responses yes;
};
C
  grep -q bind-dns /etc/bind/named.conf.local || echo 'include "/var/lib/samba/bind-dns/named.conf";' >>/etc/bind/named.conf.local
  sed -i '/^\[global\]/a\	server services = -dns' /etc/samba/smb.conf
  systemctl start named samba-ad-dc
else
  systemctl disable -q --now named; systemctl stop samba-ad-dc
  samba_upgradedns --dns-backend=SAMBA_INTERNAL | tail -1
  sed -i '/server services = -dns/d' /etc/samba/smb.conf
  systemctl start samba-ad-dc
fi
for _ in $(seq 60); do [ "$(dig +short +time=1 +tries=1 @127.0.0.1 "$(hostname -s).$(testparm -s --parameter-name=realm 2>/dev/null)" A)" ] && break; sleep 0.5; done
for _ in $(seq 100); do [ -n "$(ss -Hltn 'sport = :3269')" ] && break; sleep 0.2; done
systemctl is-active samba-ad-dc; journalctl -u named -u apparmor --since -2min --no-pager 2>/dev/null | grep -v 'built with' | grep -iE 'denied|error|failed' | tail -3 || true
