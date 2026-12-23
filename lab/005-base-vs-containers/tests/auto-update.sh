#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2154,SC2329  # lib.sh sets failed; functions run through expect and wait_for
# podman auto-update when a tag moves in the registry: only after a backup, and rolled back from a local tag.
. /tests/lib.sh
export RESTIC_PASSWORD; RESTIC_PASSWORD=$(head -c 24 /dev/urandom | base64)
TAG=localhost:5000/pg:17 RB=localhost/rollback/au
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
  # reset-failed: a deliberate deploy must not count towards systemd's limit of 5 starts in 10 s
  as_svc systemctl --user daemon-reload; as_svc systemctl --user reset-failed au.service 2>/dev/null
  as_svc systemctl --user restart au.service && wait_for ready
}
ready() { as_svc podman exec au pg_isready -q -h 127.0.0.1 -U postgres; }
sql() { as_svc podman exec au psql -U postgres -Atc "$1"; }
has_row() { [ "$(sql 'select v from t')" = kept ]; }
is_version() { wait_for ready && [ "$(sql 'show server_version')" = "$1" ]; }
image_id() { as_svc podman image inspect "$1" --format '{{.Id}}' 2>/dev/null; }
running_id() { as_svc podman container inspect au --format '{{.Image}}'; }
auto_updated() { [ -n "$(as_svc podman container inspect au --format '{{index .Config.Labels "io.containers.autoupdate"}}')" ]; }
healthy() { for _ in $(seq 20); do ready >/dev/null 2>&1 && return 0; sleep 0.5; done; echo "health check failed"; return 1; }
# If the image changed since it was tagged :running (or the container is gone), that image becomes :previous.
keep_previous() {
  local old; old=$(image_id "$RB:running") || return 0
  if [ "$old" != "$(running_id 2>/dev/null)" ]; then as_svc podman tag "$old" "$RB:previous" || return 1; fi
  as_svc podman untag "$RB:running" "$RB:running"
}
# The job from the decision, for one container: update REPO [interrupted]
update() {
  local rc=0
  keep_previous || return 1   # only finds a :running tag if the last job was interrupted
  as_svc podman exec au pg_dumpall -U postgres | restic -q -r "$1" backup --stdin --stdin-filename au.sql || return 1
  if auto_updated; then as_svc podman tag "$(running_id)" "$RB:running" || return 1; fi
  as_svc podman auto-update --rollback=false --format '{{.Unit}} updated={{.Updated}}' || rc=1
  if [ "${2:-}" = interrupted ]; then return "$rc"; fi
  keep_previous || return 1   # also after a failed update: that is when the old image is needed
  healthy || rc=1
  if [ "$rc" = 0 ]; then as_svc podman image prune -f >/dev/null; fi
  return "$rc"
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
echo "# from here only the job's own tags keep the old image"
as_svc podman untag "$PG_OLD" "$PG_OLD"; as_svc podman untag "$PG_NEW" "$PG_NEW"
expect ok "next daily run, nothing new" update /srv/repo-au
as_svc podman stop -t 1 registry >/dev/null
expect ok "roll back to :previous, without a registry" deploy "$RB:previous"
expect ok "old version runs again" is_version 17.5
expect ok "data after update and rollback" has_row
as_svc podman start registry >/dev/null; wait_for curl -sf http://127.0.0.1:5000/v2/
expect ok "daily run while rolled back" update /srv/repo-au
expect ok "restart while rolled back" as_svc systemctl --user restart au.service
expect ok "still the old version" is_version 17.5

echo "# a job that is interrupted right after the update (here the tag moves from 17.6 to 17.5)"
expect ok "back on the tag" deploy "$TAG" AutoUpdate=registry
expect ok "17.6 runs" is_version 17.6
expect ok "the tag moves" publish "$RB:previous"
expect ok "interrupted job" update /srv/repo-au interrupted
expect ok "17.5 runs" is_version 17.5
expect ok "next daily run finishes the bookkeeping" update /srv/repo-au
expect ok "roll back to :previous" deploy "$RB:previous"
expect ok "17.6 runs again" is_version 17.6
expect ok "data is still there" has_row

echo "# an update to an image that does not work"
expect ok "a broken image is published under the tag's name" publish "$RESTIC_IMG"
expect ok "back on the working image, with updates on" as_svc podman tag "$RB:previous" "$TAG"
expect ok "deploy it" deploy "$TAG" AutoUpdate=registry
expect fail "the job reports the broken update" update /srv/repo-au
expect fail "next daily run stops at the backup" update /srv/repo-au
expect ok "roll back to :previous" deploy "$RB:previous"
expect ok "17.6 runs again" is_version 17.6
expect ok "data survived the broken update" has_row
exit "$failed"
