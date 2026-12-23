#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Lab for spike #9: three Debian 13 VMs in one Docker container.
#   lab.sh up                  build and start (downloads the Debian cloud image once)
#   lab.sh ssh NAME [CMD...]   run a command in dc-native, dc-ct or client
#   lab.sh play FILE [ARGS]    run a playbook from ansible/
#   lab.sh down [--purge]      remove the VMs (--purge: also the cached image)
set -euo pipefail
cd "$(dirname "$0")"
C=freehold-lab-009
case ${1:?usage: lab.sh up|ssh|play|down} in
  up)
    docker build -q -t "$C" -f runner/Containerfile runner
    docker run -d --name "$C" --hostname "$C" --device /dev/kvm --device /dev/net/tun \
      --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 \
      -v "$C":/work -v "$PWD":/lab:ro "$C"
    until docker exec "$C" sh -c '[ "$(pgrep -c qemu-system)" = 3 ]' 2>/dev/null; do
      [ "$(docker inspect -f '{{.State.Running}}' "$C")" = true ] || { docker logs "$C"; exit 1; }
      sleep 2
    done
    docker exec "$C" vms wait ;;
  ssh) n=$2; shift 2; exec docker exec -i "$C" vms ssh "$n" "$@" ;;
  play) shift; exec docker exec -w /lab/ansible -e ANSIBLE_CONFIG=/lab/ansible/ansible.cfg "$C" ansible-playbook "$@" ;;
  down)
    docker rm -f "$C" >/dev/null 2>&1 || true
    if [ "${2:-}" = --purge ]; then docker volume rm "$C" >/dev/null 2>&1 || true
    else docker run --rm --entrypoint sh -v "$C":/work "$C" -c 'cd /work && rm -f dc-*.qcow2 client.qcow2 *-seed.iso *.console'; fi ;;
  *) echo "unknown command $1" >&2; exit 2 ;;
esac
