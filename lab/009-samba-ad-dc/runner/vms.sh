#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2016 # single-quoted commands expand on the VM, not here
# Inside the runner container: network and virtual machines.
#   vms run            bridge, NAT, DNS, then all VMs (container entrypoint)
#   vms wait           wait until every VM accepts SSH and cloud-init is done
#   vms ssh NAME ...   run a command in a VM as root
set -euo pipefail
W=/work
IMAGE_URL=${IMAGE_URL:-https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2}
declare -A IP=([dc-native]=10.78.0.11 [dc-ct]=10.78.0.12 [client]=10.78.0.20)
SSH=(ssh -i "$W/id" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=3)

network() {
  ip link add br0 type bridge
  ip addr add 10.78.0.1/24 dev br0
  ip link set br0 up
  nft -f - <<N
table ip lab {
  chain post {
    type nat hook postrouting priority srcnat;
    ip saddr 10.78.0.0/24 oifname "eth0" masquerade
  }
}
N
  # Forwarder for the DCs, plus the only DNS the VMs know before a DC exists.
  dnsmasq --listen-address=10.78.0.1 --bind-interfaces --no-hosts
}

start_vm() {
  local n=$1 ip=${IP[$1]} mac
  mac=52:54:00:78:00:$(printf %02x "${ip##*.}")
  if [ ! -e "$W/$n.qcow2" ]; then
    qemu-img create -q -f qcow2 -b base.qcow2 -F qcow2 "$W/$n.qcow2" 16G
    cat >"$W/user-data" <<C
#cloud-config
hostname: $n
disable_root: false
ssh_authorized_keys: ["$(cat "$W/id.pub")"]
C
    cat >"$W/network" <<C
version: 2
ethernets:
  lan: {match: {macaddress: "$mac"}, set-name: eth0, addresses: [$ip/24], gateway4: 10.78.0.1, nameservers: {addresses: [10.78.0.1]}}
C
    printf 'instance-id: %s\nlocal-hostname: %s\n' "$n" "$n" >"$W/meta-data"
    cloud-localds -N "$W/network" "$W/$n-seed.iso" "$W/user-data" "$W/meta-data"
  fi
  ip tuntap add "tap-${ip##*.}" mode tap
  ip link set "tap-${ip##*.}" master br0 up
  qemu-system-x86_64 -name "$n" -enable-kvm -cpu host -smp 2 -m 1536 -display none \
    -drive "file=$W/$n.qcow2,if=virtio" -drive "file=$W/$n-seed.iso,if=virtio,format=raw,readonly=on" \
    -netdev "tap,id=n,ifname=tap-${ip##*.},script=no,downscript=no" -device "virtio-net-pci,netdev=n,mac=$mac" \
    -device virtio-rng-pci -serial "file:$W/$n.console" -daemonize
}

case ${1:?} in
  run)
    [ -e "$W/id" ] || ssh-keygen -q -t ed25519 -N '' -f "$W/id"
    [ -e "$W/adminpass" ] || (umask 077; echo "Lab-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')-Aa1" >"$W/adminpass")
    [ -e "$W/base.qcow2" ] || { curl -fsSL -o "$W/base.tmp" "$IMAGE_URL"; mv "$W/base.tmp" "$W/base.qcow2"; }
    network
    for n in "${!IP[@]}"; do start_vm "$n"; done
    exec sleep infinity ;;
  wait)
    for n in "${!IP[@]}"; do
      for _ in $(seq 120); do "${SSH[@]}" "root@${IP[$n]}" true 2>/dev/null && break; sleep 2; done
      "${SSH[@]}" "root@${IP[$n]}" 'cloud-init status --wait >/dev/null || true; echo "$(hostname) $(uname -r) $(cat /etc/debian_version)"'
    done ;;
  ssh) n=$2; shift 2; exec "${SSH[@]}" "root@${IP[$n]}" "$@" ;;
  *) echo "unknown command $1" >&2; exit 2 ;;
esac
