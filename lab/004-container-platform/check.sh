#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# For each stack on each lab host: HTTPS status, certificate check against the
# lab CA, the issuer, and the client address the app sees (X-Forwarded-For).
#   check.sh [STACK...]      default: whoami site
set -euo pipefail
if [ $# -gt 0 ]; then STACKS=("$@"); else STACKS=(whoami site); fi
ROOT=$(mktemp) BODY=$(mktemp)
trap 'rm -f "$ROOT" "$BODY"' EXIT
curl -sk https://10.77.0.2:15000/roots/0 >"$ROOT"
echo "client address of this machine on the lab network: $(ip -4 -o addr show | awk '/10\.77\.0\./ {print $4}')"
for host in podman:10.77.0.11 docker:10.77.0.12; do
  rt=${host%%:*} ip=${host##*:}
  for s in "${STACKS[@]}"; do
    n=$s.$rt.lab.test
    res=$(curl -s -o "$BODY" -w 'http=%{http_code} verify=%{ssl_verify_result}' --max-time 10 \
      --cacert "$ROOT" --resolve "$n:443:$ip" "https://$n/" || true)
    issuer=$(timeout 10 openssl s_client -connect "$ip:443" -servername "$n" </dev/null 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null || true)
    xff=$(grep -m1 '^X-Forwarded-For' "$BODY" || true)
    printf '%-24s %s %s %s\n' "$n" "$res" "${issuer:-no-cert}" "${xff:+$xff}"
  done
done
