#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2016,SC2154,SC2329  # lib.sh sets failed; quoted commands expand on the VM; functions run through expect
# The update job on alfa1: the pgdemo database image moves in the lab registry.
. "$(dirname "$0")/lib.sh"
S=$I/customers/alfa/state.yml
cp "$S" /work/alfa-state.good
publish() { skopeo copy -q --src-tls-verify=false --dest-tls-verify=false "docker://10.79.0.1:5000/$1" docker://10.79.0.1:5000/pg:17; }
job() { on alfa1 'systemctl start freehold-update.service'; local rc=$?; on alfa1 'journalctl -q -o cat -u freehold-update.service _SYSTEMD_INVOCATION_ID=$(systemctl show -P InvocationID freehold-update.service)' | grep -vE '^$|pam_unix'; return "$rc"; }
sql() { svc alfa1 "podman exec pgdemo-db psql -U postgres -Atc \"$1\""; }
version() { [ "$(sql 'show server_version')" = "$1" ]; }
previous() { [ "$(svc alfa1 podman run --rm --network none --entrypoint postgres localhost/rollback/pgdemo-db:previous --version)" = "postgres (PostgreSQL) $1" ]; }
two() { [ "$(svc alfa1 podman exec pgtwo-db postgres --version)" = "postgres (PostgreSQL) $1" ]; }
worker() { [ "$(svc alfa1 podman exec pgdemo-worker postgres --version)" = "postgres (PostgreSQL) $1" ]; }
kept() { [ "$(sql 'select v from t')" = kept ]; }
status() { on alfa1 "python3 -c 'import json; print(json.load(open(\"/var/lib/freehold/update-status.json\"))[\"services\"][\"$1\"][\"result\"])'"; }
is() { [ "$(status "$1")" = "$2" ]; }
sql "create table t(v text); insert into t values ('kept')" >/dev/null
publish pg:17.6
expect fail "no backup command yet (#6), so no update" job
expect ok "still 17.5" version 17.5
# Stand-in for #6, with the same contract: argument = service, exit 0 = the backup is safe.
vms ssh alfa1 'cat >/usr/local/sbin/freehold-backup && chmod 755 /usr/local/sbin/freehold-backup' <<'B'
#!/bin/sh
set -e
[ "$1" = pgdemo ] || exit 0
cd / && runuser -u freehold -- env XDG_RUNTIME_DIR=/run/user/5000 podman exec pgdemo-db pg_dumpall -U postgres >/root/pgdemo.sql
B
expect ok "backup works, so the update runs" job
expect ok "17.6 runs" version 17.6
expect ok "17.5 is kept as :previous" previous 17.5
expect ok "the worker on the same image moved too" worker 17.6
echo "# pgtwo uses the same image name, with updates paused"
expect ok "pgtwo still runs 17.5" two 17.5
expect ok "restart pgtwo" svc alfa1 systemctl --user restart pgtwo-db.service
expect ok "still 17.5" wait_for two 17.5
expect ok "the backup was taken" on alfa1 'grep -c kept /root/pgdemo.sql'
expect ok "next daily run, nothing new" job
expect ok "17.5 is still :previous" previous 17.5
echo "# an unhealthy stack is skipped"
publish pg:17.5
svc alfa1 podman pause pgdemo-db >/dev/null
expect fail "the job alerts" job
expect ok "pgdemo was skipped" is pgdemo skipped
svc alfa1 podman unpause pgdemo-db >/dev/null
expect ok "still 17.6" version 17.6
echo "# a faulty image"
publish broken:1
expect fail "the job reports the broken update" job
expect fail "next daily run skips it" job
expect ok "pgdemo was skipped" is pgdemo skipped
expect ok "the last good image is still :previous" previous 17.6
echo "# roll back through the desired state"
sed -i '/^  pgdemo:/a\    rollback: [db, worker]' "$S"
expect ok "apply" play site.yml --limit customer_alfa
expect ok "17.6 runs again" wait_for version 17.6
expect ok "the data survived" kept
expect ok "restart pgtwo" svc alfa1 systemctl --user restart pgtwo-db.service
expect ok "pgtwo is untouched by the rollback" wait_for two 17.5
expect ok "daily run while rolled back" job
expect ok "still 17.6" version 17.6
expect ok "second run changes nothing" unchanged site.yml --limit customer_alfa
echo "# fixed image, back to normal"
publish pg:17.6
cp /work/alfa-state.good "$S"
expect ok "apply" play site.yml --limit customer_alfa
expect ok "17.6 runs" wait_for version 17.6
expect ok "daily run" job
exit "$failed"
