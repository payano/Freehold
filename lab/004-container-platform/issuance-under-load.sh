#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Add and remove N stacks with never-used names (each needs a new certificate)
# while a loop requests an existing stack, and count failed requests. This is
# the moment a certificate is issued or renewed in production.
#   issuance-under-load.sh HOST N
set -euo pipefail
cd "$(dirname "$0")"
HOST=$1 N=$2
ANSIBLE_PLAYBOOK=${ANSIBLE_PLAYBOOK:-ansible-playbook}
case $HOST in
  host-podman) RT=podman IP=10.77.0.11 ;;
  host-docker) RT=docker IP=10.77.0.12 ;;
  *) echo "unknown host $HOST" >&2; exit 2 ;;
esac
ROOT=$(mktemp) LOG=$(mktemp)
trap 'rm -f "$ROOT" "$LOG"' EXIT
curl -sk https://10.77.0.2:15000/roots/0 >"$ROOT"
DEF='{"image": "docker.io/traefik/whoami:v1.11.0", "port": 80, "volumes": {}}'

( while :; do
    printf '%s %s\n' "$(date +%T.%N)" "$(curl -s -o /dev/null -w '%{http_code} %{errormsg}' --max-time 2 \
      --cacert "$ROOT" --resolve "site.$RT.lab.test:443:$IP" "https://site.$RT.lab.test/" || true)"
  done ) >"$LOG" &
LOOP=$!

for i in $(seq "$N"); do
  name=iss$i-$(date +%s)
  [ "$RT" = docker ] && ./lab.sh dns "$name.docker.lab.test" host-docker >/dev/null
  (cd ansible && "$ANSIBLE_PLAYBOOK" -l "$HOST" stack.yml -e "{\"stack\": \"$name\", \"stack_def\": $DEF}" >/dev/null)
  status=000
  for _ in $(seq 30); do
    status=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert "$ROOT" \
      --resolve "$name.$RT.lab.test:443:$IP" "https://$name.$RT.lab.test/" || true)
    [ "$status" = 200 ] && break
    sleep 1
  done
  echo "$name.$RT.lab.test: new certificate, answers $status"
  (cd ansible && "$ANSIBLE_PLAYBOOK" -l "$HOST" stack.yml -e "{\"stack\": \"$name\", \"stack_def\": $DEF}" -e state=absent >/dev/null)
done
kill "$LOOP"
echo "== requests to site.$RT.lab.test during $N issuances"
awk '{n++; c[$2]++} END {for (k in c) printf "status %s: %d of %d\n", k, c[k], n}' "$LOG"
awk '$2 != 200 {print "  not 200:", $0}' "$LOG"
