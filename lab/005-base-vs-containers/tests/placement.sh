#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2154  # lib.sh sets failed
# Can VPN and backup do their job from a rootless container (the #4 platform)?
. /tests/lib.sh
echo "# VPN: create a WireGuard interface in the host's network namespace"
expect ok "native: create wg interface" ip link add wg-native type wireguard
expect fail "rootless container, host network, NET_ADMIN: create wg interface" \
  as_svc podman run --rm --network=host --cap-add=NET_ADMIN --user=0 --entrypoint ip "$PG_OLD" link add wg-ct type wireguard
expect ok "native wg interface exists on the host" ip -br link show wg-native
expect fail "container wg interface exists on the host" ip -br link show wg-ct
echo "# Backup: read root-owned state (stand-in for the DC's private directory, mode 0700)"
install -d -m 0700 /srv/placement; echo data >/srv/placement/secret.ldb; chmod 0600 /srv/placement/secret.ldb
export RESTIC_PASSWORD; RESTIC_PASSWORD=$(head -c 24 /dev/urandom | base64)
restic -q -r /srv/repo-placement init
expect ok "native restic as root" restic -q -r /srv/repo-placement backup /srv/placement
expect fail "rootless restic container with the directory mounted" \
  as_svc podman run --rm -v /srv/placement:/data:ro --entrypoint sh "$RESTIC_IMG" -c \
    'export RESTIC_PASSWORD=lab; restic -q -r /tmp/r init && restic -q -r /tmp/r backup /data'
exit "$failed"
