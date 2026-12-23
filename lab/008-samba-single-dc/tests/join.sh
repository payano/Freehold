#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Join the client to dc1's domain with adcli and SSSD, and make the users the other tests log in as.
# shellcheck disable=SC1091,SC2016,SC2154
. "$(dirname "$0")/lib.sh"
R=ad.alfa.lab.test P=$(cat /work/user.pass)
for u in anna bo; do printf '%s\n%s\n' "$P" "$P" | timeout 60 vms ssh dc1 "setsid samba-tool user create $u" 2>/dev/null; done
timeout 60 vms ssh client "hostnamectl set-hostname client.$R; cat >/etc/krb5.conf; chmod 644 /etc/krb5.conf" <<K
[libdefaults]
  default_realm = ${R^^}
  dns_lookup_kdc = true
  rdns = false
K
timeout 60 vms ssh client "adcli join --stdin-password --domain $R --computer-name CLIENT --host-fqdn client.$R --service-name host" </work/alfa.pass
timeout 60 vms ssh client 'umask 077; cat >/etc/sssd/sssd.conf; systemctl restart sssd; pam-auth-update --package --enable mkhomedir sss 2>/dev/null
  printf "GSSAPIAuthentication yes\n" >/etc/ssh/sshd_config.d/20-gssapi.conf; systemctl restart ssh' <<S
[sssd]
services = nss, pam
domains = $R
[domain/$R]
id_provider = ad
access_provider = ad
cache_credentials = true
use_fully_qualified_names = false
fallback_homedir = /home/%u
default_shell = /bin/bash
ad_gpo_access_control = permissive
S
expect ok "the client is joined" on client 'adcli testjoin'
expect ok "a domain user is known" wait_for on client 'id anna'
exit "$failed"
