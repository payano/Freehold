#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Upstream release status and Debian 13 package candidates quoted in the write-up.
#   upstream-status.sh > evidence/15-upstream.txt
set -euo pipefail
echo "== GitHub ($(date -u +%F))"
for r in caddyserver/caddy traefik/traefik podman-container-tools/podman containers/aardvark-dns \
         moby/moby docker/compose containrrr/watchtower letsencrypt/pebble; do
  curl -sf "https://api.github.com/repos/$r" | python3 -c '
import json, sys
d = json.load(sys.stdin)
lic = (d.get("license") or {}).get("spdx_id")
print("%-32s archived=%s licence=%s" % (d["full_name"], d["archived"], lic), end=" ")'
  curl -sf "https://api.github.com/repos/$r/releases/latest" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d["tag_name"], d["published_at"][:10])'
done
echo "== aardvark-dns fd fix (PR #710)"
curl -sf https://api.github.com/repos/containers/aardvark-dns/pulls/710 \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["title"], "merged", d["merged_at"])'
echo "== Debian 13 candidates, with trixie-backports enabled"
docker run --rm docker.io/library/debian:trixie sh -c '
  echo "deb http://deb.debian.org/debian trixie-backports main" > /etc/apt/sources.list.d/bp.list
  apt-get update -qq >/dev/null
  for p in podman netavark aardvark-dns passt docker.io containerd caddy; do
    printf "%-14s %s\n" "$p" "$(apt-cache policy "$p" | sed -n "s/ *Candidate: //p")"
  done'
