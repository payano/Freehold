#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Inside the runner: a private inventory with two customers. Secrets are generated here and stay in the lab's volume.
set -euo pipefail
W=/work I=/work/inventory
[ -e "$W/age.key" ] || age-keygen -o "$W/age.key" 2>/dev/null
mkdir -p "$I"; printf 'creation_rules:\n  - path_regex: secrets\\.sops\\.yml$\n    age: %s\n' "$(age-keygen -y "$W/age.key")" >"$I/.sops.yaml"
cat >"$I/hosts.yml" <<Y
all:
  vars: {ansible_user: root, ansible_ssh_private_key_file: /work/id}
  children:
    customer_alfa: {hosts: {dc1: {ansible_host: 10.80.0.11}}}
    customer_beta: {hosts: {dcb: {ansible_host: 10.80.0.12}}}
Y
for x in alfa:dc1:ALFA beta:dcb:BETA; do
  IFS=: read -r c h wg <<<"$x"; mkdir -p "$I/customers/$c"
  cat >"$I/customers/$c/state.yml" <<Y
customer: $c
domain: $c.lab.test
services:
  samba-ad:
    enabled: true
    hosts: [$h]
    settings: {realm: ad.$c.lab.test, workgroup: $wg, client_networks: 10.80.0.0/24, dns_forwarders: 10.80.0.1}
    secrets: {administrator-password: samba-administrator}
Y
  p="Lab-$(openssl rand -hex 12)-Aa1"; (umask 077; echo "$p" >"$W/$c.pass")
  (cd "$I" && printf 'samba-administrator: %s\n' "$p" | sops encrypt --filename-override "customers/$c/secrets.sops.yml" /dev/stdin >"$W/s.new")
  mv "$W/s.new" "$I/customers/$c/secrets.sops.yml"
done
(umask 077; echo "User-$(openssl rand -hex 10)-Aa1" >"$W/user.pass")
