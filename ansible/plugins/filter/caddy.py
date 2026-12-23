# SPDX-License-Identifier: GPL-3.0-or-later
"""Adjust Caddy JSON rendered by `caddy adapt` (spike #4, finding 8).

With socket activation every site has `bind fd/4`, and the Caddyfile adapter
copies that into the ACME solvers' bind host. They then accept on the shared
HTTPS socket while a certificate is issued, and break some normal requests.
Bound to 127.0.0.1 inside the container they are unreachable, and the challenge
is answered by the server on fd/3. The Caddyfile has no option for this.
"""
import json


def caddy_solver_bind(text):
    config = json.loads(text)
    policies = config.get("apps", {}).get("tls", {}).get("automation", {}).get("policies", [])
    for policy in policies:
        for issuer in policy.get("issuers", []):
            if issuer.get("module") == "acme":
                issuer.setdefault("challenges", {})["bind_host"] = "127.0.0.1"
    return json.dumps(config, indent=2, sort_keys=True) + "\n"


class FilterModule:
    def filters(self):
        return {"caddy_solver_bind": caddy_solver_bind}
