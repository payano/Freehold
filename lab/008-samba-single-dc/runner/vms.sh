#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2016 # expands on the VM, not here
# Inside the runner container: network, DNS and three Debian 13 VMs.
#   vms run | wait [NAME...] | ssh NAME [CMD...]
#   vms rebuild NAME            throw the VM away and start a new, empty one with the same name
#   vms start NAME              start a VM that was powered off
#   vms snapshot NAME FILE      back up the running VM's disk
#   vms revert NAME FILE        replace the VM's disk by such a backup and start it
set -euo pipefail
W=/work NET=10.80.0
IMAGE_URL=${IMAGE_URL:-https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2}
declare -A IP=([dc1]=11 [dcb]=12 [client]=20)
SSH=(ssh -i "$W/id" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=3)

boot() {
  local n=$1 mac; mac=52:54:00:80:00:${IP[$1]}
  qemu-system-x86_64 -name "$n" -enable-kvm -cpu host -smp 2 -m 1536 -display none -pidfile "$W/$n.pid" \
    -drive "file=$W/$n.qcow2,if=virtio,id=disk0" -drive "file=$W/$n-seed.iso,if=virtio,format=raw,readonly=on" \
    -netdev "tap,id=n,ifname=tap-$n,script=no,downscript=no" -device "virtio-net-pci,netdev=n,mac=$mac" \
    -qmp "unix:$W/$n.qmp,server=on,wait=off" -chardev "socket,path=$W/$n.qga,server=on,wait=off,id=qga" \
    -device virtio-serial -device virtserialport,chardev=qga,name=org.qemu.guest_agent.0 \
    -device virtio-rng-pci -serial "file:$W/$n.console" -daemonize
}
create() { # overwrites an old disk of the same name
  local n=$1 mac; mac=52:54:00:80:00:${IP[$1]}
  qemu-img create -q -f qcow2 -b base.qcow2 -F qcow2 "$W/$n.qcow2" 16G
  printf '#cloud-config\nhostname: %s\ndisable_root: false\nssh_authorized_keys: ["%s"]\n' "$n" "$(cat "$W/id.pub")" >"$W/$n-user"
  cat >"$W/$n-net" <<C
version: 2
ethernets:
  lan: {match: {macaddress: "$mac"}, set-name: eth0, addresses: [$NET.${IP[$n]}/24], gateway4: $NET.1, nameservers: {addresses: [$NET.1]}}
C
  printf 'instance-id: %s-%s\nlocal-hostname: %s\n' "$n" "$RANDOM" "$n" >"$W/$n-meta"
  cloud-localds -N "$W/$n-net" "$W/$n-seed.iso" "$W/$n-user" "$W/$n-meta"
  boot "$n"
}
kill_vm() { # like pulling the plug
  local p; p=$(cat "$W/$1.pid"); kill -9 "$p"
  for _ in $(seq 100); do kill -0 "$p" 2>/dev/null || return 0; sleep 0.1; done
  echo "$1 does not stop" >&2; return 1
}

cmd=${1:?}; shift
case $cmd in
  run)
    [ -e "$W/id" ] || ssh-keygen -q -t ed25519 -N '' -f "$W/id"
    [ -e "$W/base.qcow2" ] || { curl -fsSL -o "$W/base.tmp" "$IMAGE_URL"; mv "$W/base.tmp" "$W/base.qcow2"; }
    ip link add br0 type bridge && ip addr add $NET.1/24 dev br0 && ip link set br0 up
    nft "add table ip lab; add chain ip lab post { type nat hook postrouting priority srcnat; }; add rule ip lab post ip saddr $NET.0/24 oifname \"eth0\" masquerade"
    # Stands for the office router: sends each AD domain to its DC, everything else to the internet.
    dnsmasq --listen-address=$NET.1 --bind-interfaces --no-hosts --server=/ad.alfa.lab.test/$NET.11 --server=/ad.beta.lab.test/$NET.12
    for n in "${!IP[@]}"; do ip tuntap add "tap-$n" mode tap; ip link set "tap-$n" master br0 up; create "$n"; done
    exec sleep infinity ;;
  wait)
    [ $# -gt 0 ] || set -- "${!IP[@]}"
    for n in "$@"; do
      { for _ in $(seq 240); do "${SSH[@]}" "root@$NET.${IP[$n]}" true 2>/dev/null && break; sleep 0.5; done
        "${SSH[@]}" "root@$NET.${IP[$n]}" 'cloud-init status --wait >/dev/null || true; echo "$(hostname): Debian $(cat /etc/debian_version), kernel $(uname -r)"'; } &
    done; wait ;;
  ssh) n=$1; shift; exec "${SSH[@]}" "root@$NET.${IP[$n]}" "$@" ;;
  rebuild) kill_vm "$1"; create "$1" ;;
  snapshot) python3 /usr/local/lib/freehold-lab/qmp.py "$W/$1" "$2" ;;
  start) boot "$1" ;;
  revert) kill_vm "$1"; cp "$2" "$W/$1.qcow2"; boot "$1" ;;
  *) echo "unknown command $cmd" >&2; exit 2 ;;
esac
