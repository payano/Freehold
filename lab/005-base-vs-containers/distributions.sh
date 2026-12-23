#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Snapshot of the base OS candidates: package versions, and Debian's open CVEs for the container runtime.
#   distributions.sh [OUTDIR]   default: evidence/ (needs network; the answer changes over time)
set -euo pipefail
cd "$(dirname "$0")"
OUT=$(mkdir -p "${1:-evidence}" && cd "${1:-evidence}" && pwd)
T=$(mktemp -d); trap 'rm -r "$T"' EXIT
# shellcheck disable=SC2016  # expanded inside the container
APT='apt-get update -qq >/dev/null 2>&1; for p in podman crun aardvark-dns samba-ad-dc restic wireguard-tools; do
  apt-cache madison $p | head -n1 | sed "s/  */ /g"; done'
# shellcheck disable=SC2016
DNF='dnf -q install -y epel-release >/dev/null 2>&1; for p in podman crun aardvark-dns samba-dc restic wireguard-tools; do
  r=$(dnf -q repoquery --latest-limit=1 --qf "%{name} | %{version}-%{release} | %{repoid}\n" $p 2>/dev/null | sort -u); echo " ${r:-$p | NOT PACKAGED}"; done'
query() { { echo "== $1"; docker run --rm "$1" bash -c "$2"; } >"$T/$3" 2>/dev/null; }
query debian:13 "$APT" 1 & query ubuntu:26.04 "$APT" 2 & query almalinux:10 "$DNF" 3 & query fedora:45 "$DNF" 4 &
for p in podman crun; do curl -sSf -m 60 "https://security-tracker.debian.org/tracker/source-package/$p" -o "$T/$p.html" & done
wait
{ echo "Taken $(date -u +%F)"; sed -s '/^ *$/d; s/^ *//' "$T"/[1-4]; } >"$OUT/distributions.txt"
python3 -I - "$T/podman.html" "$T/crun.html" >"$OUT/runtime-cves.txt" <<'P'
import datetime, html, re, sys
print("Open issues in Debian's security tracker, taken", datetime.date.today())
for f in sys.argv[1:]:
    page = open(f).read().split("Resolved issues")[0]
    print("==", re.sub(r".*/|\.html", "", f))
    for row in re.findall(r"<tr>(.*?)</tr>", page, re.S):
        cells = [html.unescape(re.sub("<[^>]+>", "", c)).strip() for c in re.findall(r"<t[dh][^>]*>(.*?)</t[dh]>", row, re.S)]
        if cells and (cells[0].startswith("CVE-") or cells[0] == "Bug"):
            print(" | ".join(c[:75] for c in cells))
P
