#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Rebuild the lab for decision #5 and write the evidence files.
#   run.sh [OUTDIR]   default: evidence/; removes the lab afterwards (KEEP=1 keeps it)
# Lab only: the host stand-in runs privileged so rootless Podman can nest in it.
set -euo pipefail
cd "$(dirname "$0")"
OUT=$(mkdir -p "${1:-evidence}" && cd "${1:-evidence}" && pwd)
H=freehold-lab-005
# shellcheck disable=SC1091
mapfile -t IMAGES < <(. tests/lib.sh; printf '%s\n' "$PG_OLD" "$PG_NEW" "$RESTIC_IMG" "$NODE_IMG" "$REGISTRY_IMG")

cleanup() { docker rm -f "$H" >/dev/null 2>&1 || true; docker volume rm "$H-var" "$H-home" >/dev/null 2>&1 || true; }
[ -n "${KEEP:-}" ] || trap cleanup EXIT
cleanup

docker build -q -f ../004-container-platform/host/Containerfile -t freehold-lab-host:trixie ../004-container-platform/host >/dev/null
docker build -q -f Containerfile -t "$H" . >/dev/null
docker run -d --name "$H" --hostname dc1 --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
  --sysctl net.ipv4.ip_unprivileged_port_start=1024 \
  -v "$H-var:/var" -v "$H-home:/home" -v "$PWD/tests:/tests:ro" "$H" >/dev/null
for _ in $(seq 60); do
  docker exec "$H" systemctl is-active --quiet user@1000.service && break
  sleep 0.5
done

# Images are cached in the workstation's Docker, so a second run downloads nothing.
# The tests touch separate state, so they run side by side too.
pids=()
for i in "${IMAGES[@]}"; do
  { docker image inspect "$i" >/dev/null 2>&1 || docker pull -q "$i" >/dev/null; } \
    && docker save "$i" | docker exec -i "$H" bash -c '. /tests/lib.sh; as_svc podman load -q' >/dev/null & pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
rc=0; pids=()
for t in placement native-backup container-backup; do
  docker exec "$H" bash "/tests/$t.sh" >"$OUT/$t.txt" 2>&1 & pids+=($!)
done
for p in "${pids[@]}"; do wait "$p" || rc=1; done
# On its own: this one removes an image name the others use.
docker exec "$H" bash /tests/auto-update.sh >"$OUT/auto-update.txt" 2>&1 || rc=1
# Last and alone: this one stops the whole service account.
docker exec "$H" bash /tests/runtime-failure.sh >"$OUT/runtime-failure.txt" 2>&1 || rc=1
grep -HE '^(PASS|FAIL)' "$OUT"/{placement,native-backup,container-backup,auto-update,runtime-failure}.txt | sed 's|^[^:]*/||'
exit $rc
