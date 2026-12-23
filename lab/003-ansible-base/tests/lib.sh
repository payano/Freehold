# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Shared by the tests, which run in the runner container.
set -uo pipefail
export failed=0 I=/work/inventory
on() { local h=$1; shift; vms ssh "$h" "$@" </dev/null; }
# svc HOST CMD...: as the service account, in its systemd user session
svc() { local h=$1; shift; on "$h" "cd / && runuser -u freehold -- env XDG_RUNTIME_DIR=/run/user/5000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/5000/bus $*"; }
play() { ansible-playbook -i "$I/hosts.yml" -e @/work/lab-vars.yml "$@" 2>&1; }
# expect ok|fail NAME CMD...: run CMD, show the end of its output, compare the result
expect() {
  local want=$1 name=$2 got=ok out; shift 2
  out=$("$@" 2>&1) || got=fail
  [ -z "$out" ] || printf '%s\n' "$out" | tail -n "${LINES_SHOWN:-5}" | sed 's/^/    /'
  if [ "$got" = "$want" ]; then echo "PASS $name (expected: $want)"; else echo "FAIL $name (wanted $want, got $got)"; failed=1; fi
}
# https HOSTNAME PATH: through the proxy, verified against Pebble's root only
https() { curl -sS -m 10 --cacert /work/acme/root.pem "https://$1$2"; }
fetch_root() { curl -sS --cacert /work/acme/cert.pem https://acme.lab.test:15000/roots/0 >/work/acme/root.pem; }
wait_for() { for _ in $(seq 60); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
unchanged() { local out; out=$(play "$@") && printf '%s\n' "$out" | grep 'changed=' && ! grep -qE 'changed=[1-9]' <<<"$out"; }
