#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Show that adding and removing one stack leaves the other stacks alone.
#   demo-add-remove.sh HOST STACK      e.g. demo-add-remove.sh host-podman kuma
# While the stack is added and removed, a loop requests the stacks that are
# already running through the proxy and counts any response that is not 200.
# Container IDs and start times of the other stacks are compared before/after.
set -euo pipefail
cd "$(dirname "$0")"
HOST=$1 STACK=$2
ANSIBLE_PLAYBOOK=${ANSIBLE_PLAYBOOK:-ansible-playbook}
case $HOST in
  host-podman) RT=podman IP=10.77.0.11 PS=(docker exec "$HOST" su - freehold -c "XDG_RUNTIME_DIR=/run/user/1000 podman ps -a --format '{{.Names}} {{.ID}} {{.StartedAt}}'") ;;
  host-docker) RT=docker IP=10.77.0.12 PS=(docker exec "$HOST" sh -c "docker inspect --format '{{.Name}} {{.Id}} {{.State.StartedAt}}' \$(docker ps -aq)") ;;
  *) echo "unknown host $HOST" >&2; exit 2 ;;
esac
ROOT=$(mktemp)
LOG=$(mktemp) BEFORE=$(mktemp) AFTER=$(mktemp)
trap 'rm -f "$ROOT" "$LOG" "$BEFORE" "$AFTER"' EXIT
curl -sk https://10.77.0.2:15000/roots/0 >"$ROOT"

probe() {  # one request to an existing stack; prints the HTTP status
  curl -s -o /dev/null -w '%{http_code}\n' --max-time 2 --cacert "$ROOT" \
    --resolve "$1.$RT.lab.test:443:$IP" "https://$1.$RT.lab.test/" || true
}

echo "== containers before"; "${PS[@]}" | sort | tee "$BEFORE"
( while :; do for s in whoami site; do echo "$(date +%T.%N) $s $(probe "$s")"; done; sleep 0.1; done ) >"$LOG" &
LOOP=$!

echo "== add $STACK ($(date +%T.%N))"
(cd ansible && "$ANSIBLE_PLAYBOOK" -l "$HOST" stack.yml -e stack="$STACK" | grep -E '^(changed|ok|fatal)|RECAP|failed=')
for _ in $(seq 60); do case $(probe "$STACK") in [23]??) break ;; esac; sleep 2; done
echo "new stack answers: $(probe "$STACK")"
"${PS[@]}" | sort

echo "== remove $STACK ($(date +%T.%N))"
(cd ansible && "$ANSIBLE_PLAYBOOK" -l "$HOST" stack.yml -e stack="$STACK" -e state=absent | grep -E '^(changed|ok|fatal)|RECAP|failed=')
echo "removed stack answers: $(probe "$STACK")"
echo "== done ($(date +%T.%N))"
sleep 1; kill "$LOOP"

echo "== containers after"; "${PS[@]}" | sort | tee "$AFTER"
echo "== other stacks unchanged (diff of names, IDs, start times; empty means identical)"
diff "$BEFORE" "$AFTER" && echo "identical"
echo "== requests to the other stacks during add+remove"
awk '{n++; c[$3]++} END {for (k in c) printf "status %s: %d of %d\n", k, c[k], n}' "$LOG"
awk '$3 != 200 {print "  not 200:", $0}' "$LOG"
