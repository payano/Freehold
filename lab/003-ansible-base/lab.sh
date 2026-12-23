#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Lab for build #3: two fresh Debian 13 VMs and the machine that runs Ansible, in one container.
#   lab.sh up                  build and start (downloads the Debian cloud image once)
#   lab.sh ssh NAME [CMD...]   run a command in alfa1 or beta1
#   lab.sh play FILE [ARGS]    run a playbook from ansible/ on the lab inventory
#   lab.sh sh [CMD...]         run a command in the runner
#   lab.sh down [--purge]      remove the VMs (--purge: also the cached images)
set -euo pipefail
cd "$(dirname "$0")"
C=freehold-lab-003
case ${1:?usage: lab.sh up|ssh|play|sh|down} in
  up)
    docker build -q -t "$C" -f runner/Containerfile ../..
    docker run -d --name "$C" --hostname "$C" --device /dev/kvm --device /dev/net/tun \
      --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 -v "$C":/work -v "$PWD/../..":/repo:ro "$C" >/dev/null
    until docker exec "$C" sh -c '[ "$(pgrep -c qemu-system)" = 2 ]' 2>/dev/null; do
      [ "$(docker inspect -f '{{.State.Running}}' "$C")" = true ] || { docker logs "$C"; exit 1; }
      sleep 1
    done
    docker exec "$C" vms wait
    docker exec "$C" bash /repo/lab/003-ansible-base/runner/prepare.sh ;;
  ssh) n=$2; shift 2; exec docker exec -i "$C" vms ssh "$n" "$@" ;;
  play) shift; exec docker exec -w /repo/ansible "$C" ansible-playbook -i /work/inventory/hosts.yml -e @/work/lab-vars.yml "$@" ;;
  sh) shift; exec docker exec -i -w /repo/ansible "$C" "$@" ;;
  down)
    docker rm -f "$C" >/dev/null 2>&1 || true
    if [ "${2:-}" = --purge ]; then docker volume rm "$C" >/dev/null 2>&1 || true
    else docker run --rm --entrypoint sh -v "$C":/work "$C" -c 'cd /work && rm -rf ./*1.qcow2 ./*-seed.iso ./*.console inventory acme age.key'; fi ;;
  *) echo "unknown command $1" >&2; exit 2 ;;
esac
