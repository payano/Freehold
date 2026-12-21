#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Bring up / tear down the lab for spike #4 (container platform).
#   lab.sh up     network, Pebble ACME CA + DNS, two Debian 13 host stand-ins
#   lab.sh down   remove everything this script created
#   lab.sh dns NAME HOST   point NAME at host-podman or host-docker in the lab DNS
# Lab only: the host stand-ins run privileged so a container runtime can nest.
set -euo pipefail
cd "$(dirname "$0")"

NET=freehold-lab
SUBNET=10.77.0.0/24
PEBBLE_TAG=2.10.3
declare -A IP=([pebble]=10.77.0.2 [challtestsrv]=10.77.0.3 [host-podman]=10.77.0.11 [host-docker]=10.77.0.12)

up() {
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create --subnet "$SUBNET" "$NET"
  docker build -q -f host/Containerfile -t freehold-lab-host:trixie host >/dev/null
  docker run -d --name challtestsrv --network "$NET" --ip "${IP[challtestsrv]}" \
    "ghcr.io/letsencrypt/pebble-challtestsrv:$PEBBLE_TAG" \
    -defaultIPv4 "${IP[host-podman]}" -defaultIPv6 "" -dnsserver ":53" -http01 "" -https01 "" -tlsalpn01 "" -doh ""
  docker run -d --name pebble --network "$NET" --ip "${IP[pebble]}" \
    -e PEBBLE_VA_NOSLEEP=1 -v "$PWD/pebble/pebble-config.json:/test/config/lab.json:ro" \
    "ghcr.io/letsencrypt/pebble:$PEBBLE_TAG" -config /test/config/lab.json -dnsserver "${IP[challtestsrv]}:53"
  for h in host-podman host-docker; do
    docker run -d --name "$h" --hostname "$h" --network "$NET" --ip "${IP[$h]}" \
      --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
      --sysctl net.ipv4.ip_unprivileged_port_start=1024 \
      -v "$h-var:/var" -v "$h-home:/home" freehold-lab-host:trixie
  done
  # The CA certificate that signs Pebble's own API endpoint, for the proxies to trust.
  docker cp pebble:/test/certs/pebble.minica.pem pebble/pebble.minica.pem
}

dns() {
  curl -sf --json "{\"host\":\"$1\",\"addresses\":[\"${IP[$2]}\"]}" "http://${IP[challtestsrv]}:8055/add-a"
}

down() {
  docker rm -f host-podman host-docker pebble challtestsrv 2>/dev/null || true
  docker volume rm host-podman-var host-podman-home host-docker-var host-docker-home 2>/dev/null || true
  docker network rm "$NET" 2>/dev/null || true
  rm -f pebble/pebble.minica.pem
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  dns) dns "$2" "$3" ;;
  *) echo "usage: $0 up|down|dns NAME HOST" >&2; exit 2 ;;
esac
