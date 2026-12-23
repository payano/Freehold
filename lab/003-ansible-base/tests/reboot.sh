#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2016,SC2154,SC2329  # lib.sh sets failed; quoted commands expand on the VM; functions run through expect
# Both hosts were just rebooted: everything starts without Ansible.
. "$(dirname "$0")/lib.sh"
fetch_root
for h in alfa1 beta1; do
  expect ok "$h answers" wait_for on "$h" true
  LINES_SHOWN=12 expect ok "$h: all services healthy" on "$h" freehold-host health
  on "$h" 'echo "    up $(cut -d. -f1 /proc/uptime) s"'
  expect ok "whoami.${h%1}.lab.test answers" wait_for https "whoami.${h%1}.lab.test" /
done
exit "$failed"
