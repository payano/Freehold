#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2016 # expands on the VM, not here
# Inside the runner container: network, registry, ACME server and two fresh Debian 13 VMs.
#   vms run | wait | ssh NAME [CMD...]
set -euo pipefail
W=/work
IMAGE_URL=${IMAGE_URL:-https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2}
declare -A IP=([alfa1]=10.79.0.11 [beta1]=10.79.0.12)
SSH=(ssh -i "$W/id" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=3)

start_vm() {
  local n=$1 ip=${IP[$1]} mac extra=""
  mac=52:54:00:79:00:$(printf %02x "${ip##*.}")
  # beta1 already has two more accounts, so useradd would hand out other ranges than on alfa1.
  [ "$n" = beta1 ] && extra='users: [default, {name: anna}, {name: bo}]'
  if [ ! -e "$W/$n.qcow2" ]; then
    qemu-img create -q -f qcow2 -b base.qcow2 -F qcow2 "$W/$n.qcow2" 16G
    cat >"$W/$n-user" <<C
#cloud-config
hostname: $n
disable_root: false
ssh_authorized_keys: ["$(cat "$W/id.pub")"]
$extra
C
    cat >"$W/$n-net" <<C
version: 2
ethernets:
  lan: {match: {macaddress: "$mac"}, set-name: eth0, addresses: [$ip/24], gateway4: 10.79.0.1, nameservers: {addresses: [10.79.0.1]}}
C
    printf 'instance-id: %s\nlocal-hostname: %s\n' "$n" "$n" >"$W/$n-meta"
    cloud-localds -N "$W/$n-net" "$W/$n-seed.iso" "$W/$n-user" "$W/$n-meta"
  fi
  ip tuntap add "tap-${ip##*.}" mode tap
  ip link set "tap-${ip##*.}" master br0 up
  qemu-system-x86_64 -name "$n" -enable-kvm -cpu host -smp 2 -m 2048 -display none \
    -drive "file=$W/$n.qcow2,if=virtio" -drive "file=$W/$n-seed.iso,if=virtio,format=raw,readonly=on" \
    -netdev "tap,id=n,ifname=tap-${ip##*.},script=no,downscript=no" -device "virtio-net-pci,netdev=n,mac=$mac" \
    -device virtio-rng-pci -serial "file:$W/$n.console" -daemonize
}

case ${1:?} in
  run)
    [ -e "$W/id" ] || ssh-keygen -q -t ed25519 -N '' -f "$W/id"
    [ -e "$W/base.qcow2" ] || { curl -fsSL -o "$W/base.tmp" "$IMAGE_URL"; mv "$W/base.tmp" "$W/base.qcow2"; }
    ip link add br0 type bridge && ip addr add 10.79.0.1/24 dev br0 && ip link set br0 up
    nft 'add table ip lab; add chain ip lab post { type nat hook postrouting priority srcnat; }; add rule ip lab post ip saddr 10.79.0.0/24 oifname "eth0" masquerade'
    # The runner uses the lab's DNS as well; other names go to the DNS Docker gave it.
    [ -e /etc/resolv.upstream ] || cp /etc/resolv.conf /etc/resolv.upstream
    echo "nameserver 10.79.0.1" >/etc/resolv.conf
    dnsmasq --listen-address=10.79.0.1 --bind-interfaces --no-hosts --resolv-file=/etc/resolv.upstream \
      --address=/alfa.lab.test/10.79.0.11 --address=/beta.lab.test/10.79.0.12 \
      --address=/registry.lab.test/10.79.0.1 --address=/acme.lab.test/10.79.0.1
    REGISTRY_STORAGE_FILESYSTEM_ROOTDIRECTORY="$W/registry" registry serve /etc/registry.yml >"$W/registry.log" 2>&1 &
    # A CA for Pebble's own HTTPS endpoint, made for this lab run only.
    mkdir -p "$W/acme"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj "/CN=lab ACME endpoint" \
      -addext "subjectAltName=DNS:acme.lab.test" -keyout "$W/acme/key.pem" -out "$W/acme/cert.pem" 2>/dev/null
    printf '{"pebble":{"listenAddress":"10.79.0.1:14000","managementListenAddress":"10.79.0.1:15000","certificate":"%s","privateKey":"%s","httpPort":80,"tlsPort":443}}\n' \
      "$W/acme/cert.pem" "$W/acme/key.pem" >"$W/acme/pebble.json"
    PEBBLE_WFE_NONCEREJECT=0 pebble -config "$W/acme/pebble.json" -dnsserver 10.79.0.1:53 >"$W/pebble.log" 2>&1 &
    for n in "${!IP[@]}"; do start_vm "$n"; done
    exec sleep infinity ;;
  wait)
    for n in "${!IP[@]}"; do
      for _ in $(seq 120); do "${SSH[@]}" "root@${IP[$n]}" true 2>/dev/null && break; sleep 1; done
      "${SSH[@]}" "root@${IP[$n]}" 'cloud-init status --wait >/dev/null || true; echo "$(hostname) $(uname -r) $(cat /etc/debian_version)"' &
    done
    wait ;;
  ssh) n=$2; shift 2; exec "${SSH[@]}" "root@${IP[$n]}" "$@" ;;
  *) echo "unknown command $1" >&2; exit 2 ;;
esac
