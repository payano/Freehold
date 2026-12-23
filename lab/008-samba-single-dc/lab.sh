#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Lab for spike #8: two domain controllers and a client (Debian 13 VMs) in one container.
#   lab.sh up | ssh NAME [CMD...] | play FILE [ARGS] | sh [CMD...]
#   lab.sh down        remove the container and its volume with all VMs (the Debian image is downloaded again)
set -euo pipefail
cd "$(dirname "$0")"
C=freehold-lab-008
case ${1:?usage: lab.sh up|ssh|play|sh|down} in
  up)
    docker build -q -t freehold-lab-003 -f ../003-ansible-base/runner/Containerfile ../.. >/dev/null
    docker build -q -t "$C" -f runner/Containerfile runner >/dev/null
    docker run -d --init --name "$C" --hostname "$C" --device /dev/kvm --device /dev/net/tun \
      --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 -v "$C":/work -v "$PWD/../..":/repo:ro "$C" >/dev/null
    until docker exec "$C" sh -c '[ "$(pgrep -c qemu-system)" = 3 ]' 2>/dev/null; do
      [ "$(docker inspect -f '{{.State.Running}}' "$C")" = true ] || { docker logs "$C"; exit 1; }
      sleep 1
    done
    docker exec "$C" vms wait
    docker exec "$C" bash /repo/lab/008-samba-single-dc/runner/prepare.sh ;;
  ssh) n=$2; shift 2; exec docker exec -i "$C" vms ssh "$n" "$@" ;;
  play) shift; exec docker exec -w /repo/ansible "$C" ansible-playbook -i /work/inventory/hosts.yml "$@" ;;
  sh) shift; exec docker exec -i -w /repo/ansible "$C" "$@" ;;
  down)
    docker rm -f "$C" >/dev/null 2>&1 || true
    docker volume rm "$C" >/dev/null 2>&1 || true ;;
  *) echo "unknown command $1" >&2; exit 2 ;;
esac
