#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Rebuild the lab for build #3 from fresh VMs and write the evidence files.
#   run.sh [OUTDIR]   default: evidence/; KEEP=1 keeps the VMs afterwards
set -euo pipefail
cd "$(dirname "$0")"
OUT=$(mkdir -p "${1:-evidence}" && cd "${1:-evidence}" && pwd)
[ -n "${KEEP:-}" ] || trap './lab.sh down' EXIT
./lab.sh down
./lab.sh up | tee "$OUT/00-hosts.txt"
./lab.sh sh sh -c 'ansible --version | head -1; sops --version --disable-version-check; age --version; python3 --version' >>"$OUT/00-hosts.txt"
rc=0
# Two fresh hosts, side by side: the base alone, twice, on alfa1; everything, twice, on beta1.
{ ./lab.sh play base.yml --limit customer_alfa >"$OUT/01-base-first.txt" 2>&1 \
  && ./lab.sh play base.yml --limit customer_alfa >"$OUT/02-base-second.txt" 2>&1 \
  && ./lab.sh play site.yml --limit customer_alfa >"$OUT/02b-site-after-base.txt" 2>&1; } & a=$!
{ ./lab.sh play site.yml --limit customer_beta >"$OUT/03-site-first.txt" 2>&1 \
  && ./lab.sh play site.yml --limit customer_beta >"$OUT/03b-site-second.txt" 2>&1; } & b=$!
wait "$a" || rc=1
wait "$b" || rc=1
grep -H 'changed=' "$OUT"/0[123]*.txt | sed 's|^.*/||'
for f in 02-base-second 03b-site-second; do
  grep -q 'changed=0 ' "$OUT/$f.txt" || { echo "FAIL $f changed something"; rc=1; }
done
T=/repo/lab/003-ansible-base/tests
./lab.sh sh sh -c 'PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -v -s tests 2>&1; python3 tools/freehold_state.py services --services services;
  ansible-playbook validate.yml' >"$OUT/08-unit-tests.txt" 2>&1 || rc=1
./lab.sh sh "$T/base.sh" >"$OUT/04-base.txt" 2>&1 || rc=1
# Different hosts, so these two run side by side.
./lab.sh sh "$T/update.sh" >"$OUT/05-update-job.txt" 2>&1 & a=$!
{ ./lab.sh sh "$T/change.sh" >"$OUT/06-desired-state.txt" 2>&1; r=$?
  ./lab.sh sh "$T/interrupted.sh" >"$OUT/09-interrupted.txt" 2>&1 && [ "$r" = 0 ]; } & b=$!
wait "$a" || rc=1
wait "$b" || rc=1
# After a reboot everything must come back by itself.
for h in alfa1 beta1; do ./lab.sh ssh "$h" 'systemctl reboot' || true; done
sleep 5
./lab.sh sh "$T/reboot.sh" >"$OUT/07-reboot.txt" 2>&1 || rc=1
grep -hcE '^PASS' "$OUT"/0[45679]-*.txt | paste -sd+ | sed 's/^/passed: /'
grep -HE '^FAIL' "$OUT"/0[45679]-*.txt && rc=1
exit "$rc"
