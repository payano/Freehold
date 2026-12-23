# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Helpers shared by the tests. Tests run as root on the lab host.
set -uo pipefail
export PG_OLD=docker.io/library/postgres:17.5-alpine PG_NEW=docker.io/library/postgres:17.6-alpine
export RESTIC_IMG=docker.io/restic/restic:0.18.0 REGISTRY_IMG=docker.io/library/registry:2.8.3 NODE_IMG=quay.io/prometheus/node-exporter:v1.9.0
export failed=0
# as_svc CMD...: run as the unprivileged service account, in its systemd user session
as_svc() { (cd /home/freehold && runuser -u freehold -- env XDG_RUNTIME_DIR=/run/user/1000 HOME=/home/freehold "$@"); }
# expect ok|fail NAME CMD...: run CMD, print its last output lines, compare the result
expect() {
  local want=$1 name=$2 got=ok out; shift 2
  out=$("$@" 2>&1) || got=fail
  [ -z "$out" ] || printf '%s\n' "$out" | tail -n 4 | sed 's/^/    /'
  if [ "$got" = "$want" ]; then echo "PASS $name (expected: $want)"; else echo "FAIL $name (wanted $want, got $got)"; failed=1; fi
}
wait_for() { for _ in $(seq 80); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done; return 1; }
