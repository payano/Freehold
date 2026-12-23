# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Shared by the tests, which run in the runner container.
set -uo pipefail
export failed=0 I=/work/inventory HERE=/repo/lab/008-samba-single-dc
on() { local h=$1; shift; timeout 120 vms ssh "$h" "$@" </dev/null; }
play() { timeout 600 ansible-playbook -i "$I/hosts.yml" "$@" 2>&1; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}'; }
# expect ok|fail NAME CMD...: run CMD, show the end of its output, compare the result
expect() {
  local want=$1 name=$2 got=ok out; shift 2
  out=$("$@" 2>&1) || got=fail
  [ -z "$out" ] || printf '%s\n' "$out" | tail -n "${LINES_SHOWN:-3}" | cut -c1-200 | sed 's/^/    /'
  if [ "$got" = "$want" ]; then echo "PASS $name (expected: $want)"; else echo "FAIL $name (wanted $want, got $got)"; failed=1; fi
}
# refused TEXT NAME CMD...: CMD must fail, and say why
refused() {
  local text=$1 name=$2 out rc=0; shift 2
  out=$("$@" 2>&1) || rc=$?
  printf '%s\n' "$out" | tail -n 1 | cut -c1-200 | sed 's/^/    /'
  if [ "$rc" != 0 ] && grep -qF -- "$text" <<<"$out"; then echo "PASS refused: $name"; else echo "FAIL not refused as it should be: $name"; failed=1; fi
}
wait_for() { for _ in $(seq 90); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
# The 24 protocol checks of lab 009, from the client. In a mount namespace of its own,
# so that it does not change the client's DNS and two can run at once.
protocols() { # dc1|dcb
  local a; case $1 in dc1) a="10.80.0.11 ad.alfa.lab.test ALFA" ;; dcb) a="10.80.0.12 ad.beta.lab.test BETA" ;; esac
  on "$1" cat /var/lib/samba/private/tls/freehold-ca.pem | timeout 20 vms ssh client "cat >/root/ca-$1.pem; touch /root/dc-ca.pem"
  timeout 300 vms ssh client "unshare -m bash -c 'cp /etc/resolv.conf /run/resolv-$1; mount --bind /run/resolv-$1 /etc/resolv.conf; mount --bind /root/ca-$1.pem /root/dc-ca.pem; bash /root/tests/check-dc.sh $a'" \
    <"/work/$([ "$1" = dc1 ] && echo alfa || echo beta).pass" | tee /tmp/checks-"$1"
  grep -q ': 0 failed' /tmp/checks-"$1"
}
