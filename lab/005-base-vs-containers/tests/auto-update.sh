#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2154,SC2329  # lib.sh sets failed; functions run through expect and wait_for
# podman auto-update when a tag moves in the registry: only after a backup, and rolled back from a local tag.
. /tests/lib.sh
export RESTIC_PASSWORD; RESTIC_PASSWORD=$(head -c 24 /dev/urandom | base64)
TAG=localhost:5000/pg:17 KEEP=localhost/rollback/au:previous
Q=/home/freehold/.config/containers/systemd/au
# Lab only: a registry on loopback, without TLS, whose tag the test can move.
install -d /etc/containers/registries.conf.d
printf '[[registry]]\nlocation = "localhost:5000"\ninsecure = true\n' >/etc/containers/registries.conf.d/lab.conf
as_svc podman run -d --name registry -p 127.0.0.1:5000:5000 "$REGISTRY_IMG" >/dev/null
wait_for curl -sf http://127.0.0.1:5000/v2/
publish() { as_svc podman push -q "$1" "docker://$TAG"; }
head -c 24 /dev/urandom | base64 | as_svc podman secret create au-password - >/dev/null
as_svc mkdir -p "$Q"
# deploy IMAGE [AutoUpdate line]
deploy() {
  cat >"$Q/au.container" <<EOF
[Container]
ContainerName=au
Image=$1
${2:-}
Volume=au-data:/var/lib/postgresql/data
Secret=au-password
Environment=POSTGRES_PASSWORD_FILE=/run/secrets/au-password
NoNewPrivileges=true
[Service]
Restart=always
EOF
  as_svc systemctl --user daemon-reload && as_svc systemctl --user restart au.service && wait_for ready
}
ready() { as_svc podman exec au pg_isready -q -h 127.0.0.1 -U postgres; }
sql() { as_svc podman exec au psql -U postgres -Atc "$1"; }
has_row() { [ "$(sql 'select v from t')" = kept ]; }
is_version() { wait_for ready && [ "$(sql 'show server_version')" = "$1" ]; }
# The order the decision requires: backup, tag the running image, update. Any failure stops the chain.
update() {
  as_svc podman exec au pg_dumpall -U postgres | restic -q -r "$1" backup --stdin --stdin-filename au.sql || return 1
  as_svc podman tag "$(as_svc podman container inspect au --format '{{.Image}}')" "$KEEP" || return 1
  as_svc podman auto-update --rollback=false --format '{{.Unit}} {{.Updated}}'
}
expect ok "publish old version under the tag" publish "$PG_OLD"
expect ok "deploy the tag" deploy "$TAG" AutoUpdate=registry
expect ok "old version runs" is_version 17.5
sql "create table t(v text); insert into t values ('kept')"
expect ok "the tag moves to the new version" publish "$PG_NEW"
expect fail "backup fails (no repository), so no update" update /srv/no-such-repo
expect ok "still the old version" is_version 17.5
restic -q -r /srv/repo-au init
expect ok "backup works, so the update runs" update /srv/repo-au
expect ok "new version runs" is_version 17.6
expect ok "restart on the same tag does not go back" as_svc systemctl --user restart au.service
expect ok "still the new version" is_version 17.6
echo "# drop the other name of the old image, stop the registry, then prune as podman-auto-update.service does"
as_svc podman untag "$PG_OLD" "$PG_OLD"
as_svc podman stop -t 1 registry >/dev/null
expect ok "prune" as_svc podman image prune -f
expect ok "roll back to the local tag, without a registry" deploy "$KEEP"
expect ok "old version runs again" is_version 17.5
expect ok "data after update and rollback" has_row
exit "$failed"
