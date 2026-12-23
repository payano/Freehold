#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2154,SC2329  # lib.sh sets failed; functions run through expect and wait_for
# Containerised service: upgrade, rollback, then dump + volume backup by the host's restic and both restores.
. /tests/lib.sh
export RESTIC_PASSWORD; RESTIC_PASSWORD=$(head -c 24 /dev/urandom | base64)
R() { restic -q -r /srv/repo-container "$@"; }
Q=/home/freehold/.config/containers/systemd/db
VOL=/home/freehold/.local/share/containers/storage/volumes/db-data
head -c 24 /dev/urandom | base64 | as_svc podman secret create db-password - >/dev/null
as_svc mkdir -p "$Q"
deploy() {
  cat >"$Q/db.container" <<EOF
[Container]
ContainerName=db
Image=$1
Volume=db-data:/var/lib/postgresql/data
Secret=db-password
Environment=POSTGRES_PASSWORD_FILE=/run/secrets/db-password
NoNewPrivileges=true
[Service]
Restart=always
EOF
  as_svc systemctl --user daemon-reload && as_svc systemctl --user restart db.service && wait_for ready
}
ready() { as_svc podman exec db pg_isready -q -h 127.0.0.1 -U postgres; }
sql() { as_svc podman exec db psql -U postgres -Atc "$1"; }
has_row() { [ "$(sql 'select v from t')" = kept ]; }
version() { sql 'show server_version'; }
expect ok "deploy old version" deploy "$PG_OLD"; version
sql "create table t(v text); insert into t values ('kept')"
expect ok "upgrade = change the image tag, restart the unit" deploy "$PG_NEW"; version
expect ok "data after upgrade" has_row
expect ok "roll back = old tag, restart" deploy "$PG_OLD"; version
expect ok "data after rollback" has_row

R init
dump() { as_svc podman exec db pg_dumpall -U postgres | R backup --stdin --stdin-filename db.sql; }
expect ok "online dump streamed into restic" dump
as_svc systemctl --user stop db.service
owner=$(stat -c %u:%g "$VOL/_data/PG_VERSION"); echo "owner inside the volume, seen from the host: $owner"
expect ok "cold volume backup by restic as root" R backup "$VOL"
wipe() { as_svc podman volume rm -f db-data >/dev/null; test ! -e "$VOL"; }


echo "# the same files on a host where the account got another subordinate ID range (user 'other')"
grep -H . /etc/subuid
cp -a "$VOL/_data" /srv/moved-volume
in_userns() { (cd / && runuser -u "$1" -- env HOME="/home/$1" XDG_RUNTIME_DIR= podman unshare cat /srv/moved-volume/PG_VERSION); }
expect ok "readable with the original range" in_userns freehold
expect fail "readable with another range" in_userns other

expect ok "wipe the volume" wipe
as_svc podman volume create db-data >/dev/null
expect ok "restore the volume" R restore latest --path "$VOL" --target /
expect ok "owner restored" test "$(stat -c %u:%g "$VOL/_data/PG_VERSION")" = "$owner"
expect ok "service starts on the restored volume" deploy "$PG_OLD"
expect ok "data after volume restore" has_row

as_svc systemctl --user stop db.service
expect ok "wipe the volume again" wipe
expect ok "deploy the newer version empty" deploy "$PG_NEW"
load() { R dump --path /db.sql latest /db.sql | as_svc podman exec -i db psql -q -U postgres; }
expect ok "load the dump into the newer version" load
expect ok "data after dump restore" has_row
exit "$failed"
