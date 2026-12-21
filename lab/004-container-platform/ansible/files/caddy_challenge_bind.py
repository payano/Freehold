#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Read Caddy JSON (from `caddy adapt`) on stdin, write it to stdout with every
ACME issuer's challenge solver bound to 127.0.0.1.

Why: with socket activation every site has `bind fd/4`, and the Caddyfile
adapter copies that into `challenges.bind_host`. Caddy's HTTP-01/TLS-ALPN-01
solvers then also accept on the shared HTTPS socket while a certificate is
issued or renewed, and answer some normal clients with plain HTTP or an ALPN
alert (seen in the lab). Bound to 127.0.0.1 inside the container the solvers
are unreachable, and the HTTP-01 challenge is answered by the fd/3 server.
The Caddyfile has no option for this, hence this filter.
"""
import json
import sys

config = json.load(sys.stdin)
policies = config.get("apps", {}).get("tls", {}).get("automation", {}).get("policies", [])
for policy in policies:
    for issuer in policy.get("issuers", []):
        if issuer.get("module") == "acme":
            issuer.setdefault("challenges", {})["bind_host"] = "127.0.0.1"
json.dump(config, sys.stdout, indent=2, sort_keys=True)
sys.stdout.write("\n")
