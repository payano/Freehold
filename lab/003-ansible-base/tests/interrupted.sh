#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2016,SC2154,SC2329  # lib.sh sets failed; quoted commands expand on the VM; functions run through expect
# Runs that fail after writing files must be completed by the next run (beta1 only).
. "$(dirname "$0")/lib.sh"
S=$I/customers/beta/state.yml
cp "$S" /work/beta-state.good
fetch_root
# block FILE: change it (an empty line, valid in every format) and make it immutable, so the run fails there
block() { on beta1 "echo >>$1; chattr +i $1"; }
unblock() { on beta1 "chattr -i $1"; }
# The methods sshd offers, from its refusal. ssh itself always fails here.
methods() { ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no -o BatchMode=yes root@10.79.0.12 true 2>&1 | grep -o 'denied (.*)'; }
passwords() { local m; m=$(methods); echo "$m"; [ "$m" = "denied (publickey,password)" ]; }
keys_only() { local m; m=$(methods); echo "$m"; [ "$m" = "denied (publickey)" ]; }
open_9999() { on beta1 'nft list ruleset | grep 9999'; }
name() { https whoami.beta.lab.test / | tr -d '\r' | grep -xF "Name: $1"; }
email() { svc beta1 podman exec proxy-caddy wget -qO- http://127.0.0.1:2019/config/ | grep -oF "$1"; }
echo "# the host drifted: sshd takes passwords and the firewall has an extra port"
on beta1 'sed -i "s/^PasswordAuthentication no/PasswordAuthentication yes/" /etc/ssh/sshd_config.d/10-freehold.conf && systemctl restart ssh
  sed -i "s/tcp dport 22 accept/tcp dport { 22, 9999 } accept/" /etc/nftables.conf && systemctl reload nftables'
expect ok "sshd offers passwords" passwords
expect ok "port 9999 is open" open_9999
block /etc/apt/apt.conf.d/20auto-upgrades
block /etc/freehold/services/whoami.json
sed -i 's/lab@example.org/new@example.org/' "$S"
sed -i '/^  whoami:/a\    settings: {display_name: after-the-failure}' "$S"
expect fail "run 1 stops in the base, after writing the sshd file" play base.yml --limit customer_beta
expect ok "file says no" on beta1 'grep "^PasswordAuthentication no" /etc/ssh/sshd_config.d/10-freehold.conf'
expect ok "but sshd still offers passwords" passwords
unblock /etc/apt/apt.conf.d/20auto-upgrades
unblock /etc/freehold/services/whoami.json
block /etc/containers/systemd/users/5000/whoami/whoami-app.container
expect fail "run 2 stops in whoami, after writing its environment" play site.yml --limit customer_beta
expect ok "sshd offers keys only" keys_only
expect fail "port 9999 is closed" open_9999
expect ok "file has the new name" on beta1 'grep after-the-failure /etc/freehold/env/whoami-app.env'
expect fail "but the container does not" name after-the-failure
unblock /etc/containers/systemd/users/5000/whoami/whoami-app.container
block /etc/freehold/services/proxy.json
expect fail "run 3 stops in the proxy, after writing its routes" play site.yml --limit customer_beta
expect ok "the container has the new name" name after-the-failure
expect fail "Caddy still has the old configuration" email new@example.org
unblock /etc/freehold/services/proxy.json
expect ok "run 4 completes" play site.yml --limit customer_beta
expect ok "Caddy has the new configuration" email new@example.org
expect ok "a fifth run changes nothing" unchanged site.yml --limit customer_beta
exit "$failed"
