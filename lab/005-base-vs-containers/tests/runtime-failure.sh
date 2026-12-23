#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2154,SC2329  # lib.sh sets failed; functions run through expect and wait_for
# What still reports when the container runtime's account is down?
. /tests/lib.sh
# Read the whole answer first: closing the pipe early would make curl fail.
answers() { local m; m=$(curl -sf -m 3 "http://127.0.0.1:$1/metrics") && grep '^node_exporter_build_info' <<<"$m" | cut -c1-90; }
systemctl start prometheus-node-exporter
as_svc podman run -d --name agent -p 127.0.0.1:9101:9100 "$NODE_IMG" >/dev/null
native() { answers 9100; }
container() { answers 9101; }
wait_for native; wait_for container
expect ok "native agent answers" native
expect ok "container agent answers" container
echo "# stop the service account's systemd user manager and its containers"
systemctl stop user@1000.service
loginctl terminate-user freehold 2>/dev/null; sleep 1
expect ok "native agent answers with the container account down" native
expect fail "container agent answers with the container account down" container
expect ok "native agent sees the failure (user@1000 not active)" bash -c '! systemctl is-active user@1000.service'
exit "$failed"
