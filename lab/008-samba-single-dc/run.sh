#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Everything in docs/spikes/008-samba-single-dc.md, from an empty lab. About 19 minutes.
#   run.sh [OUTDIR]   default: evidence/; KEEP=1 keeps the VMs afterwards
set -euo pipefail
cd "$(dirname "$0")"
OUT=$(mkdir -p "${1:-evidence}" && cd "${1:-evidence}" && pwd)
[ -n "${KEEP:-}" ] || trap './lab.sh down' EXIT
H=/repo/lab/008-samba-single-dc
t() { ./lab.sh sh bash "$H/tests/$1" 2>&1 || echo "FAIL $1 ended with exit code $?"; }
site() { local a=$SECONDS; ./lab.sh play site.yml --limit "customer_$1" "${@:2}" 2>&1 | grep -E 'has no domain|: ok=' | sed 's/^\[ERROR\]: //' | cut -c1-240 || true; echo "  site.yml $*: $((SECONDS-a)) s"; }
./lab.sh down
./lab.sh up >"$OUT/00-hosts.txt"
{ # dc1 and the client: joining, an outage, the restore
  ./lab.sh sh ansible-playbook -i "$H/ansible/client-inventory.yml" "$H/ansible/client.yml" >/dev/null 2>&1 & client=$!
  { site alfa -e samba_ad_new_domain=true; site alfa; } >"$OUT/01-deploy-dc1.txt" 2>&1
  wait "$client" || true
  { ./lab.sh ssh dc1 python3 - <tests/populate.py; t join.sh; } >"$OUT/02-join.txt" 2>&1
  ./lab.sh sh bash -c ". $H/tests/lib.sh; protocols dc1" >"$OUT/03-protocols.txt" 2>&1
  t outage.sh >"$OUT/04-outage.txt"
  t restore.sh >"$OUT/05-restore.txt"
} & a=$!
{ # dcb: the refusal on an empty host, DNS, VM snapshot, functional level, guards
  { site beta; site beta -e samba_ad_new_domain=true; site beta; } >"$OUT/06-deploy-dcb.txt" 2>&1
  t dns-compare.sh >"$OUT/07-dns.txt"
  t snapshot.sh >"$OUT/08-vm-snapshot.txt"
  { ./lab.sh ssh dcb bash -s <tests/functional-level.sh; ./lab.sh sh bash -c ". $H/tests/lib.sh; protocols dcb | tail -1"; } >"$OUT/09-functional-level.txt" 2>&1
  t guards.sh >"$OUT/10-guards.txt"
  t failures.sh >"$OUT/11-failures.txt"
} & b=$!
rc=0; wait "$a" || rc=1; wait "$b" || rc=1
echo "passed: $(cat "$OUT"/*.txt | grep -c '^PASS')"
grep -H '^FAIL' "$OUT"/*.txt && rc=1
exit "$rc"
