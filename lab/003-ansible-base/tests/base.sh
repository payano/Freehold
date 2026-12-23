#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2016,SC2154,SC2329  # lib.sh sets failed; quoted commands expand on the VM; functions run through expect
# What the base and the generic stack role left on the hosts.
. "$(dirname "$0")/lib.sh"
fetch_root
same_ids() {
  local a b; a=$(on alfa1 'id freehold; grep -h ^freehold: /etc/subuid /etc/subgid'); b=$(on beta1 'id freehold; grep -h ^freehold: /etc/subuid /etc/subgid')
  printf '%s\n' "$a"; [ "$a" = "$b" ] && [ "$(wc -l <<<"$a")" = 3 ]
}
echo "# beta1 had two more accounts before Ansible ran:"
on beta1 'grep -v ^freehold: /etc/subuid'
expect ok "same UID, GID and subordinate ranges on both hosts" same_ids
expect ok "Podman really uses the range" svc alfa1 'podman unshare cat /proc/self/uid_map | grep -E "1 +400000 +65536"'
expect ok "a volume file is owned from the fixed range" on alfa1 'stat -c "%u:%g %n" /home/freehold/.local/share/containers/storage/volumes/pgdemo-db/_data/PG_VERSION | grep ^4000'
expect fail "the account cannot log in" on alfa1 'su - freehold -c true'
for h in alfa1 beta1; do
  expect fail "$h: podman-auto-update.timer is off for root" on "$h" 'systemctl is-enabled podman-auto-update.timer'
  expect fail "$h: podman-auto-update.timer is off for the service account" svc "$h" systemctl --user is-enabled podman-auto-update.timer
  expect ok "$h: freehold-update.timer is on" on "$h" 'systemctl is-enabled freehold-update.timer && systemctl is-active freehold-update.timer'
  LINES_SHOWN=12 expect ok "$h: all services healthy" on "$h" freehold-host health
  LINES_SHOWN=12 expect ok "$h: containers within the platform rules" on "$h" freehold-host audit
done
expect ok "the audit is not blind: Podman's default tmpfs has tmpcopyup" \
  svc alfa1 'sh -c "podman create -q --name probe --read-only docker.io/traefik/whoami:v1.11.0 >/dev/null && podman init probe >/dev/null && grep -c tmpcopyup \$(podman inspect --format {{.OCIConfigPath}} probe); podman rm -f probe >/dev/null"'
for c in alfa beta; do
  expect ok "whoami.$c.lab.test: verified certificate, real client address" bash -c "$(declare -f https); https whoami.$c.lab.test / | tr -d '\r' | grep -E 'X-Forwarded-For: 10.79.0.1\$'"
done
expect fail "the proxy's high port is closed from outside" curl -sS -m 3 http://10.79.0.11:8080/
expect ok "firewall survives a manual load" on alfa1 'nft -f /etc/nftables.conf && nft list table inet freehold | grep -c redirect'
expect fail "the service account cannot change its own units" svc alfa1 'sh -c "echo x >> /etc/containers/systemd/users/5000/whoami/whoami-app.container"'
echo "# podman auto-update has no option to leave a container out:"
svc alfa1 podman auto-update --help | sed -n '/^Options/,$p'
echo "# secrets"
expect ok "encrypted in the inventory, name readable" grep -oE '^pgdemo-database: ENC\[AES256_GCM' "$I/customers/alfa/secrets.sops.yml"
# The value goes over standard input, so the search itself does not write it to a log.
no_secret_on_host() {
  ! sops decrypt --extract '["pgdemo-database"]' "$I/customers/alfa/secrets.sops.yml" | vms ssh alfa1 \
    'read -r v || [ -n "$v" ]; [ ${#v} = 32 ] || echo "no value to search for"; grep -rlF -- "$v" /etc /var/log; journalctl -q --no-pager | grep -F -- "$v"' | grep .
}
expect ok "the value is in no definition, unit or log on the host" no_secret_on_host
expect ok "the container has it as a file" svc alfa1 'podman exec pgdemo-db test -s /run/secrets/db-password'
expect fail "the container does not have it in its environment" svc alfa1 'sh -c "podman exec pgdemo-db env | grep -E ^POSTGRES_PASSWORD="'
exit "$failed"
