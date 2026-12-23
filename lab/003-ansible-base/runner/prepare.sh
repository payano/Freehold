#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Inside the runner: a private inventory with two customers, encrypted secrets, and
# images in the lab registry. Everything secret is generated here and stays in the lab's volume.
set -euo pipefail
W=/work I=/work/inventory
rm -rf "$I"; mkdir -p "$I/customers/alfa" "$I/customers/beta"
[ -e "$W/age.key" ] || age-keygen -o "$W/age.key" 2>/dev/null
printf 'creation_rules:\n  - path_regex: secrets\\.sops\\.yml$\n    age: %s\n' "$(age-keygen -y "$W/age.key")" >"$I/.sops.yaml"
cat >"$I/hosts.yml" <<Y
all:
  vars: {ansible_user: root, ansible_ssh_private_key_file: /work/id}
  children:
    customer_alfa: {hosts: {alfa1: {ansible_host: 10.79.0.11}}}
    customer_beta: {hosts: {beta1: {ansible_host: 10.79.0.12}}}
Y
# The lab's own service definitions are added to the real ones.
echo 'freehold_service_dirs: [/repo/ansible/services, /repo/lab/003-ansible-base/services]' >"$W/lab-vars.yml"
for c in alfa beta; do
  cat >"$I/customers/$c/state.yml" <<Y
customer: $c
domain: $c.lab.test
services:
  proxy:
    enabled: true
    hosts: [${c}1]
    settings:
      acme_email: lab@example.org
      acme_directory: https://acme.lab.test:14000/dir
      acme_ca_pem: |
$(sed 's/^/        /' "$W/acme/cert.pem")
  whoami:
    enabled: true
    hosts: [${c}1]
Y
done
cat >>"$I/customers/alfa/state.yml" <<Y
  pgdemo:
    enabled: true
    hosts: [alfa1]
    secrets: {db-password: pgdemo-database}
  pgtwo:
    enabled: true
    hosts: [alfa1]
    auto_update: false
    secrets: {db-password: pgdemo-database}
Y
cat >>"$I/customers/beta/state.yml" <<Y
  node-exporter:
    enabled: true
    hosts: [beta1]
Y
(cd "$I" && printf 'pgdemo-database: %s\n' "$(openssl rand -hex 16)" \
  | sops encrypt --filename-override customers/alfa/secrets.sops.yml /dev/stdin >"$W/secrets.new")
mv "$W/secrets.new" "$I/customers/alfa/secrets.sops.yml"
for v in 17.5 17.6; do
  skopeo inspect --tls-verify=false "docker://10.79.0.1:5000/pg:$v" >/dev/null 2>&1 \
    || skopeo copy -q --dest-tls-verify=false "docker://docker.io/library/postgres:$v-alpine" "docker://10.79.0.1:5000/pg:$v" &
done
skopeo copy -q --dest-tls-verify=false docker://docker.io/traefik/whoami:v1.11.0 docker://10.79.0.1:5000/broken:1 &
wait
skopeo copy -q --src-tls-verify=false --dest-tls-verify=false docker://10.79.0.1:5000/pg:17.5 docker://10.79.0.1:5000/pg:17
# Lab only: the registry has no TLS. Real images come from public registries over HTTPS.
for h in alfa1 beta1; do
  vms ssh "$h" 'mkdir -p /etc/containers/registries.conf.d && printf "[[registry]]\nlocation = \"registry.lab.test:5000\"\ninsecure = true\n" >/etc/containers/registries.conf.d/lab.conf'
done
