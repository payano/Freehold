#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# What still works on a joined client while the domain controller is down, and after it is back.
# shellcheck disable=SC1091,SC2016,SC2154,SC2329
. "$(dirname "$0")/lib.sh"
R=ad.alfa.lab.test
login() { timeout 60 vms ssh client "pamtester login $1 authenticate acct_mgmt" <"${2:-/work/user.pass}"; }
ticket() { timeout 60 vms ssh client "kinit $1" </work/user.pass; }
passwd_change() { { cat /work/user.pass; echo "New-$(openssl rand -hex 8)-Aa1"; } | sed 'p;2d' | timeout 60 vms ssh client "kpasswd anna"; }
sso() { on client "runuser -u anna -- env KRB5CCNAME=FILE:/tmp/anna.cc ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o PreferredAuthentications=gssapi-with-mic -o ConnectTimeout=5 -K anna@client.$R 'echo logged in as \$(id -un)'"; }
name() { on client "getent ahostsv4 $1 | head -1 | grep ."; }
echo "# the domain controller is up"
on client "grep -q client.$R /etc/hosts || echo '10.80.0.20 client.$R client' >>/etc/hosts"
expect ok "anna logs in (her password is now cached)" login anna
expect fail "a wrong password is refused" login anna /work/age.key
timeout 30 vms ssh client "KRB5CCNAME=FILE:/tmp/anna.cc kinit anna && KRB5CCNAME=FILE:/tmp/anna.cc kvno host/client.$R && chown anna /tmp/anna.cc" </work/user.pass
expect ok "single sign-on to a service with a ticket" sso
expect ok "internet names, DNS through the router" name deb.debian.org
echo "# the domain controller is down: power off"
on dc1 'sync; echo o >/proc/sysrq-trigger' || true
sleep 3
s=$(now); expect ok "anna logs in with the cached password" login anna; echo "    took $(since "$s") s"
s=$(now); expect ok "and again, now that SSSD knows it is offline" login anna; echo "    took $(since "$s") s"
expect fail "a wrong password is still refused" login anna /work/age.key
expect fail "bo, who never logged in here, cannot log in" login bo
expect ok "anna's groups are known" on client 'id anna'
expect ok "a service ticket she already has still works" sso
expect fail "no new Kerberos ticket" ticket anna
expect fail "no password change" passwd_change
expect ok "internet names, DNS through the router" name deb.debian.org
expect ok "AD names the router has asked for lately (it caches them for 15 minutes)" name "dc1.$R"
expect fail "other AD names" on client "dig +time=2 +tries=1 +short gc._msdcs.$R A | grep '^[0-9]'"
on client 'cp /etc/resolv.conf /run/r; echo "nameserver 10.80.0.11" >/etc/resolv.conf'
expect fail "internet names, when clients use the domain controller as their DNS server" name deb.debian.org
on client 'cp /run/r /etc/resolv.conf'
echo "# the domain controller is back"
s=$(now); vms start dc1; wait_for on dc1 freehold-dc health; echo "    from power on until it answers everything: $(since "$s") s"
s=$(now); expect ok "bo, who never logged in here, can log in" wait_for login bo; echo "    after another $(since "$s") s"
exit "$failed"
