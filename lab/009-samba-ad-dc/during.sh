#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Measure from the client how long a DC is away while a command runs.
#   during.sh DC_IP SECONDS COMMAND...
set -euo pipefail
cd "$(dirname "$0")"
ip=$1 secs=$2; shift 2
f=$(mktemp); trap 'rm -f "$f"' EXIT
./lab.sh ssh client "/root/tests/probe.py $ip $secs" >"$f" & p=$!
sleep 2
"$@" >/dev/null 2>&1 || echo "  (command exited $?)"
wait "$p"; cat "$f"
