#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Does host-podman's 80/443 redirect leave traffic it only forwards alone?
# A client routes 10.77.0.12 (host-docker) through host-podman. If the redirect
# hijacked forwarded traffic, HTTPS to whoami.docker.lab.test would reach
# host-podman's Caddy, which has no certificate for it; untouched, host-docker
# answers 200.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(mktemp)
trap 'rm -f "$ROOT"; docker rm -f lab-client >/dev/null 2>&1 || true; docker exec host-podman sysctl -qw net.ipv4.ip_forward=0 || true' EXIT
curl -sk https://10.77.0.2:15000/roots/0 >"$ROOT"
docker exec host-podman sysctl -qw net.ipv4.ip_forward=1
docker run -d --rm --name lab-client --network freehold-lab --ip 10.77.0.20 --cap-add NET_ADMIN \
  --entrypoint sleep freehold-lab-host:trixie 600 >/dev/null
docker cp "$ROOT" lab-client:/root.pem
docker exec lab-client ip route add 10.77.0.12/32 via 10.77.0.11
echo "route on the client: $(docker exec lab-client ip route get 10.77.0.12 | head -1)"
docker exec lab-client curl -s -o /dev/null -w 'forwarded via host-podman: whoami.docker.lab.test http=%{http_code} verify=%{ssl_verify_result}\n' \
  --max-time 10 --cacert /root.pem --resolve whoami.docker.lab.test:443:10.77.0.12 https://whoami.docker.lab.test/ || true
echo "redirect rules on host-podman that match only local destinations: $(docker exec host-podman sh -c "nft list table inet freehold_ports | grep -c 'fib daddr type local'")"
