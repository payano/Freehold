#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Reproduce the lab measurements in docs/spikes/004-container-platform.md from
# an empty lab (upstream versions: upstream-status.sh). Needs Docker, curl,
# openssl and Python 3 on the workstation.
#   run-spike.sh OUTDIR
set -euo pipefail
cd "$(dirname "$0")"
OUT=$(realpath -m "${1:?usage: $0 OUTDIR}")
mkdir -p "$OUT"

# Ansible in a throwaway venv, collections pinned in ansible/requirements.yml.
VENV=${VENV:-$OUT/venv}
[ -x "$VENV/bin/ansible-playbook" ] || { python3 -m venv "$VENV" && "$VENV/bin/pip" install -q ansible-core; }
"$VENV/bin/ansible-galaxy" collection install -r ansible/requirements.yml -p ansible/collections >/dev/null
export ANSIBLE_PLAYBOOK=$VENV/bin/ansible-playbook ANSIBLE_DEPRECATION_WARNINGS=False PYTHONWARNINGS=ignore
play() { (cd ansible && "$ANSIBLE_PLAYBOOK" "$@"); }
demo() { ./demo-add-remove.sh "$@" 2>&1 | grep -vE '^(ok|changed|skipping):'; }

./lab.sh down >/dev/null 2>&1 || true
./lab.sh up >/dev/null
sleep 5
for s in whoami site kuma; do ./lab.sh dns "$s.docker.lab.test" host-docker >/dev/null; done

{ time play host.yml; } >"$OUT/01-host.txt" 2>&1

# Traefik first, then Caddy: the recommended setup (Caddy) is the one left
# running for the volume, port, idempotency, reboot and resource checks.
play proxy.yml -e proxy=traefik >"$OUT/02-proxy-traefik.txt" 2>&1
for s in whoami site; do play stack.yml -e stack="$s" >"$OUT/03-stack-$s.txt" 2>&1; done
sleep 15
./check.sh >"$OUT/04-check-traefik.txt"
for h in podman docker; do demo "host-$h" kuma >"$OUT/05-demo-$h-traefik.txt"; done

play proxy.yml -e proxy=caddy >"$OUT/06-proxy-caddy.txt" 2>&1
sleep 15
./check.sh >"$OUT/07-check-caddy.txt"
for h in podman docker; do demo "host-$h" kuma >"$OUT/08-demo-$h-caddy.txt"; done

for h in podman docker; do
  ./issuance-under-load.sh "host-$h" 5 2>&1 | grep -vE '^(ok|changed|skipping):' >"$OUT/16-issuance-$h-caddy.txt"
done

# Every certificate in this lab is new: Pebble starts empty and each proxy has
# its own ACME account, so each name went through a real HTTP-01 validation.
docker logs pebble 2>&1 | grep -E 'Attempting to validate|set VALID|Issued certificate' \
  | sed -E 's/^Pebble [0-9/]+ //' >"$OUT/13-acme-validations.txt"

{ play stack.yml -e stack=kuma
  play stack.yml -e stack=kuma -e state=absent
  echo "== volumes after removal without purge"
  docker exec host-docker docker volume ls --format '{{.Name}}'
  docker exec host-podman su - freehold -c 'XDG_RUNTIME_DIR=/run/user/1000 podman volume ls --format "{{.Name}}"'
  play stack.yml -e stack=kuma -e state=absent -e purge=true
  echo "== volumes after removal with purge=true"
  docker exec host-docker docker volume ls --format '{{.Name}}'
  docker exec host-podman su - freehold -c 'XDG_RUNTIME_DIR=/run/user/1000 podman volume ls --format "{{.Name}}"'
} >"$OUT/09-volumes.txt" 2>&1

{ echo "== nftables redirect on host-podman"
  docker exec host-podman nft list table inet freehold_ports
  echo "== listening sockets for HTTP(S) on host-podman"
  docker exec host-podman ss -ltnpH '( sport = :8080 or sport = :8443 or sport = :80 or sport = :443 )'
  echo "== can the service account bind the DC's ports, or the proxy's high ports?"
  docker exec host-podman runuser -u freehold -- python3 -c '
import socket
for port in (88, 389, 445, 636, 3268, 8081):
    s = socket.socket()
    try:
        s.bind(("0.0.0.0", port))
        print(port, "bind allowed")
    except OSError as e:
        print(port, "bind refused:", e.strerror)
    finally:
        s.close()
'
  echo "== forwarded traffic is not redirected"
  ./forward-check.sh
} >"$OUT/14-ports.txt" 2>&1

{ echo "== second run of every playbook (idempotency)"
  play host.yml; play proxy.yml -e proxy=caddy
  for s in whoami site; do play stack.yml -e stack="$s"; done
} 2>&1 | grep -E '^==|failed=' >"$OUT/10-idempotency.txt"

{ t0=$(date +%s)
  docker restart -t 30 host-podman host-docker >/dev/null
  for _ in $(seq 90); do [ "$(./check.sh 2>/dev/null | grep -c 'http=200')" = 4 ] && break; sleep 2; done
  echo "all routes answer 200 again $(( $(date +%s) - t0 )) s after the reboot was issued"
  ./check.sh
} >"$OUT/11-reboot.txt" 2>&1

{ echo "== Docker host: daemons (RSS MiB)"
  docker exec host-docker sh -c 'ps -o rss=,comm= -C dockerd,containerd,docker-proxy' | awk '{printf "%6.1f %s\n", $1/1024, $2}'
  echo "== Docker host: containers"
  docker exec host-docker docker stats --no-stream --format '{{.Name}} {{.MemUsage}}'
  echo "== Podman host: helper processes of the service account (RSS MiB)"
  docker exec host-podman ps -o rss=,comm= -u freehold | grep -E 'conmon|aardvark|pasta|catatonit|podman' | awk '{printf "%6.1f %s\n", $1/1024, $2}'
  echo "== Podman host: containers"
  docker exec host-podman su - freehold -c 'XDG_RUNTIME_DIR=/run/user/1000 podman stats --no-stream --format "{{.Name}} {{.MemUsage}}"'
  echo "== podman auto-update timer"
  docker exec host-podman su - freehold -c 'XDG_RUNTIME_DIR=/run/user/1000 systemctl --user list-timers podman-auto-update.timer --no-pager' | head -2
  echo "== podman auto-update --dry-run"
  docker exec host-podman su - freehold -c 'XDG_RUNTIME_DIR=/run/user/1000 podman auto-update --dry-run' || true
  echo "== versions"
  docker exec host-docker sh -c 'docker version --format "docker {{.Server.Version}}"; docker compose version'
  docker exec host-podman sh -c 'podman --version; dpkg-query -W netavark aardvark-dns passt'
} >"$OUT/12-resources.txt" 2>&1

# Last, because it changes the lab host: Debian's nftables.conf starts with
# "flush ruleset", which also removes the NAT rules Docker's embedded DNS needs
# inside the lab container (a VM has none). The host is restarted afterwards.
{ echo "== the redirect survives nftables.service (Debian's config starts with 'flush ruleset')"
  docker exec host-podman sh -c 'head -3 /etc/nftables.conf; grep -E "^Exec(Start|Reload)=" /lib/systemd/system/nftables.service; systemctl enable --now nftables.service >/dev/null 2>&1'
  for action in restart reload; do
    echo "== systemctl $action nftables.service"
    docker exec host-podman sh -c "systemctl $action nftables.service; sleep 1; nft list tables; systemctl is-active freehold-port-redirect.service"
    ./check.sh whoami
  done
  echo "== manual 'nft -f /etc/nftables.conf' (systemd does not see it), then restart the redirect unit"
  docker exec host-podman sh -c 'nft -f /etc/nftables.conf; nft list tables; systemctl restart freehold-port-redirect.service; nft list tables'
  docker exec host-podman systemctl disable --now nftables.service >/dev/null 2>&1
  docker restart -t 30 host-podman >/dev/null
} >"$OUT/17-nftables-reload.txt" 2>&1

grep -H -E 'answers|identical|status |not 200' "$OUT"/0[58]-demo-*.txt
cat "$OUT/14-ports.txt" "$OUT"/16-issuance-*.txt "$OUT/17-nftables-reload.txt"
cat "$OUT/10-idempotency.txt" "$OUT/11-reboot.txt"
