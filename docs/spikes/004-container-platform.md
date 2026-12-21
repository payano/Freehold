# Container platform: rootless Podman with quadlets, Caddy as reverse proxy

Issue: #4

## Question

How should Freehold run its containerised services (Keycloak, Nextcloud, Euro-Office, monitoring, ...) so that each service can be added to or removed from one customer's host without touching the others? Concretely:

1. Docker Engine + Compose, or Podman with quadlets (systemd units)? Judged on stability, rootless operation, systemd integration and Ansible support.
2. Traefik or Caddy as the reverse proxy that terminates TLS with automatically issued certificates?
3. What does a "stack" look like on disk, and can one be added and removed while the rest keeps serving?

The answer fixes the layout that every later service task (#7, #22, #23, #24) builds on, and feeds the decision on what goes in the base image (#5).

## Context

- Each customer gets its own host(s). Every stack on a host belongs to the same customer, so the isolation that matters most is **container → host**, not stack → stack. The host may also run the Samba AD DC natively (#5, #9): a container escape that ends as root on that host, or that can take over the DC's ports, is a domain compromise.
- Small team, everything as Ansible code, and the repo is public. The setup must be operable and handed over without tribal knowledge.
- The base OS is not decided yet (#5). Debian 13 "trixie" was used as the likely candidate; where results depend on the distribution this write-up says so.
- Services must see the real client address: Nextcloud's brute-force protection, Keycloak's audit log and any fail2ban-style blocking depend on it.
- The Proxmox lab (#2) does not exist yet, so the lab ran on a workstation with Debian 13 hosts simulated as systemd containers (see Setup).

## Alternatives considered

### Docker Engine + Docker Compose (rootful)

One `compose.yaml` per stack, managed with `docker compose` through `community.docker.docker_compose_v2`.

- Pro: Compose is the format upstream projects publish (Nextcloud, Keycloak, Collabora, OnlyOffice/Euro-Office examples), so a service is often a copy-and-adapt job.
- Pro: worked first time in the lab, including client-address preservation (iptables DNAT) and reboot recovery. It needed no workarounds.
- Pro: current versions and prompt security fixes from Docker's own apt repository (29.10.2 / Compose v5.8.1 in the lab).
- Con: a root daemon. Anyone in the `docker` group, any process with the socket, and any container escape is root on the host ([Docker: daemon attack surface](https://docs.docker.com/engine/security/#docker-daemon-attack-surface)). On a host that also runs the DC, that is the whole domain.
- Con: Debian's own `docker.io` is 26.1.5, three major versions behind, so production depends on a third-party apt repository (download.docker.com) and its signing key.
- Con: Docker writes its own firewall rules that bypass ufw and are hard to override ([Docker: packet filtering and firewalls](https://docs.docker.com/engine/network/packet-filtering-firewalls/)).
- Con: no built-in image update mechanism. The common add-on, Watchtower, is archived (Evidence, block 9).
- Con: `dockerd` + `containerd` hold about 160 MiB of RAM before any container runs (Evidence, block 8).

### Rootless Podman + quadlets (recommended)

Each stack is a directory of quadlet files (`.container`, `.network`, `.volume`, `.pod`) under the service account's `~/.config/containers/systemd/<stack>/`. Podman's systemd generator turns them into ordinary user units.

- Pro: rootless by default. Containers run in a user namespace owned by the unprivileged `freehold` account, so an escape lands as that account, not as root.
- Pro: no daemon. Each container is a normal systemd service with journald logs, `Restart=`, dependencies and boot ordering, plus built-in `podman auto-update`, whose user timer `host.yml` enables (Evidence, block 8).
- Pro: in Debian main, so there is no third-party repository to trust.
- Pro: Ansible support needs nothing special: `template` + `systemd_service` (scope user) works with every Podman version. `containers.podman` adds `podman_volume`, `podman_container` and others.
- Con: Podman (Go), netavark and aardvark-dns (Rust) have only *limited* security support in Debian 13. Fixes for Go and Rust packages usually arrive only with regular point releases ([Debian 13 release notes, 5.2.3.2](https://www.debian.org/releases/trixie/release-notes/issues.en.html)). Docker CE from Docker's repository gets fixes faster. Debian's own `docker.io` and `containerd` are Go too and have the same limitation.
- Con: Debian 13 ships Podman 5.4.2 while upstream is at 6.2.1, and trixie-backports has nothing newer (Evidence, block 9). Upstream fixes reach Debian hosts only with the next Debian release. The `podman_quadlet` Ansible module needs `podman quadlet`, which 5.4 does not have.
- Con: several sharp edges, each found and solved in code here (Findings 3–7): client address lost without socket activation, an aardvark-dns socket leak, a 90 s start delay without `network-online.target`, missing Recommends, and Docker's lab default for unprivileged ports.
- Con: upstream projects publish Compose, not quadlets, so every service needs a translation. That is ongoing work. [podlet](https://github.com/containers/podlet) (MPL-2.0) can generate a first draft.

### Rootless Docker (considered, not lab-tested)

Docker's rootless mode runs a per-user `dockerd` under RootlessKit.

- Pro: keeps Compose files unchanged while removing the root daemon.
- Con: it is a secondary mode of Docker with its own caveats. Port forwarding does not keep the client address by default and needs a different port driver ([Docker: rootless troubleshooting](https://docs.docker.com/engine/security/rootless/troubleshoot/)). It still runs a daemon per user and still lacks systemd-native units. It also needs the same third-party repository.
- Not tested in the lab: it combines Podman's operational cost (user sessions, port drivers) with Docker's (daemon, external repository) without the systemd integration. If the owner prefers Compose compatibility over systemd integration, this is the one to test next.

### Reverse proxy: Caddy with one route file per stack (recommended)

The Caddyfile does `import /etc/caddy/sites/*.caddy`. Ansible writes `sites/<stack>.caddy` and reloads Caddy gracefully, without a restart.

- Pro: the proxy needs no access to the container runtime. Routes are plain files that Ansible owns, and the proxy has no power over the containers.
- Pro: automatic TLS with HTTP-01 worked on both runtimes, including through socket activation (Evidence, blocks 2 and 5).
- Pro: graceful reload with 0 failed requests to other stacks while routes were added and removed, and while 5 new certificates were issued (Evidence, blocks 3 and 4).
- Pro: Apache-2.0, a single static binary in an official image. About 16 MiB RAM in the lab.
- Note: because of the glue below, Caddy is pinned to an exact version (`caddy:2.11.9-alpine`) and excluded from `podman auto-update`. Every Caddy upgrade goes through Ansible and `issuance-under-load.sh`.
- Con: with socket activation, Caddy needs about 20 lines of glue. The Caddyfile adapter copies the site's `bind fd/4` into the ACME solvers' bind address, so during certificate issuance or renewal the solvers also accept on the shared HTTPS socket and break some normal requests (Finding 8). Ansible renders the Caddyfile to JSON and sets the solvers' bind host to 127.0.0.1 (`files/caddy_challenge_bind.py`). This glue depends on adapter behaviour, so it must be re-tested on Caddy upgrades with `issuance-under-load.sh`.
- Con: routes are not discovered automatically. Each stack needs a route file, which the same playbook writes from one template.
- Con: with socket activation, HTTP/3 needs an extra `ListenDatagram` socket. The lab serves h1 and h2 only.

### Reverse proxy: Traefik with container labels

Traefik watches the runtime API and builds routes from container labels.

- Pro: routes are discovered automatically from labels. Rich middleware (forward auth, rate limits).
- Pro: worked on both runtimes. Its socket activation (matching `FileDescriptorName` to entry point names) needed no glue and showed no failed requests (Evidence, blocks 2 and 3).
- Con: label discovery needs the runtime socket inside an internet-facing container. With Docker that is root on the host. With rootless Podman it is full control of every stack of the service account, plus an extra `podman system service` process (about 58 MiB in earlier runs).
- Con: Ansible already knows every stack because it writes the files, so discovery adds a second source of truth without removing work.
- Fallback: Traefik's file provider (a watched directory with one file per stack) would avoid both the runtime socket and Caddy's glue. It was not tested here. If the Caddy glue becomes a burden, this is the alternative to test.

## Setup

All code is in [`lab/004-container-platform/`](../../lab/004-container-platform/). `run-spike.sh OUTDIR` rebuilds everything below from an empty lab and writes evidence files 04–17. `upstream-status.sh` writes file 15.

- Workstation: Arch Linux, Docker 29.10.2. Ansible core 2.22.1 in a venv. Collections pinned in `ansible/requirements.yml`: community.docker 5.4.2, containers.podman 1.21.2, ansible.posix 2.1.0.
- `lab.sh up` creates the network `freehold-lab` (10.77.0.0/24) with:
  - `pebble` 2.10.3 (10.77.0.2): Let's Encrypt's test ACME server, which performs real HTTP-01 validation.
  - `challtestsrv` 2.10.3 (10.77.0.3): DNS for `*.lab.test`.
  - `host-podman` (10.77.0.11) and `host-docker` (10.77.0.12): Debian 13 containers booting systemd as PID 1 (`host/Containerfile`). They run privileged only so a runtime can nest inside. That is a lab shortcut, not a production setting. Three lab adjustments make them behave like a VM: `/` as a shared mount, a provider for `network-online.target`, and `net.ipv4.ip_unprivileged_port_start=1024` (Docker sets 0 in containers).
- `ansible/host.yml`:
  - Podman host: Podman 5.4.2 from Debian with `uidmap passt aardvark-dns nftables catatonit dbus-user-session`. Service account `freehold` with lingering on. `network-online.target` pulled into boot. `ip_unprivileged_port_start` pinned to 1024. An nftables table `inet freehold_ports` (loaded by `freehold-port-redirect.service`) redirects 80→8080 and 443→8443.
  - Docker host: Docker CE 29.10.2 + Compose plugin from download.docker.com.
- `ansible/proxy.yml -e proxy=caddy|traefik` deploys the proxy as its own stack. On Podman, the proxy's ports are user socket units on 8080/8443 (`proxy.socket` for Caddy, `proxy-web.socket` + `proxy-websecure.socket` for Traefik), handed to the container by systemd. Rootless Caddy runs from JSON rendered by `tasks/caddy-render.yml`.
- `ansible/stack.yml -e stack=NAME [-e state=absent] [-e purge=true]` adds or removes one stack defined in `ansible/stacks/NAME.yml`. Test stacks: `whoami` (traefik/whoami), `site` (nginx with a volume), `kuma` (Uptime Kuma 2 with a volume, the stack that is added and removed). A Caddy route file is written for every stack whichever proxy runs.
- Layout produced on the hosts:

```text
Podman (rootless, user freehold)                Docker (rootful)
~/.config/containers/systemd/proxy/             /srv/freehold/proxy/compose.yaml
    proxy.network  proxy.container              /srv/freehold/proxy/config/{Caddyfile|traefik.yml, sites/}
~/.config/containers/systemd/<stack>/<stack>.container
~/.config/systemd/user/proxy*.socket            /srv/freehold/stacks/<stack>/compose.yaml
~/proxy/config/{Caddyfile, caddy.json, traefik.yml, sites/<stack>.caddy, kind}
/etc/freehold/port-redirect.nft (root)
volumes: <stack>-<name> (podman volume)          volumes: <stack>_<name> (compose project volume)
```

- Test scripts:
  - `check.sh` checks every route: HTTPS status, certificate verified against Pebble's root, issuer, and the `X-Forwarded-For` the app receives.
  - `demo-add-remove.sh HOST STACK` records the names, IDs and start times of all containers and starts a request loop against the stacks already running. It then adds the stack, waits for it to answer, removes it, diffs the container list and counts non-200 responses.
  - `issuance-under-load.sh HOST N` adds and removes N stacks with never-used names, each needing a new certificate, while a loop requests `site`.
  - `forward-check.sh` routes a client's traffic for `host-docker` through `host-podman` and checks that the redirect leaves it alone.

## Findings

1. **Adding and removing a stack leaves the others untouched, in all four combinations.** For each runtime/proxy pair, `kuma` was added (new certificate issued) and removed while the loop hit `whoami` and `site`. Container IDs and start times of the proxy and the other stacks were identical before and after, and every request returned 200: 906/906 (Podman+Traefik), 1040/1040 (Docker+Traefik), 565/565 (Podman+Caddy), 446/446 (Docker+Caddy) (Evidence, block 3). Volumes are kept on removal and deleted only with `purge=true` (Evidence, block 6). Adding a stack took about 20 s, plus about 70 s for the first image pull on either runtime.
2. **Both proxies issue certificates automatically on both runtimes.** Every route served a certificate from the Pebble intermediate that verified against the run's root (Evidence, block 2). Pebble starts empty and each proxy has its own ACME account, so all 22 certificates of the run went through real HTTP-01 validation (Evidence, block 5).
3. **Rootless Podman loses the client address unless the proxy is socket-activated.** With `PublishPort=80:80` on a bridge network, Podman's rootless port forwarder rewrites the source, and the app saw the proxy network's address (`X-Forwarded-For: 10.89.0.3`) while Docker passed the real one (`10.77.0.1`) (Evidence, block 10). With systemd socket units handing the listening sockets into the container, both proxies see the real client (Evidence, block 2). The playbook never publishes ports on Podman.
4. **Ports below 1024 stay root-only; nftables redirects 80/443 to the proxy's sockets.** A first version let the proxy bind 80/443 by lowering `net.ipv4.ip_unprivileged_port_start` to 80. On a host that also runs the DC, that would let any account, including a container escape, bind Kerberos and LDAP ports whenever samba is not listening. The final design keeps the kernel default of 1024, pinned by `host.yml`. The proxy's sockets listen on 8080/8443, and an `inet` nftables table redirects 80/443 there. A redirect keeps the client address. The redirect only matches traffic addressed to the host itself (`fib daddr type local`), so traffic the host forwards (VPN clients, bridges) is not touched. `forward-check.sh` routes a client through the host to the Docker host and gets that host's answer (Evidence, block 7); the first version without the match hijacked it (Evidence, block 10). Debian's `/etc/nftables.conf` starts with `flush ruleset`, and `nftables.service` loads it on both start and reload. The loading unit therefore has `PartOf=nftables.service` (follows stop and restart) and `ReloadPropagatedFrom=nftables.service` with its own `ExecReload` (follows reload), so the table is loaded again after either, and both routes still answer (Evidence, block 7). With `PartOf=` alone, a reload removed the table and 80/443 stopped answering while the unit still showed active (Evidence, block 10). systemd cannot see a manual `nft -f /etc/nftables.conf`; after one, `systemctl restart freehold-port-redirect.service` restores the table (Evidence, block 7). In the lab the service account is refused ports 88, 389, 445 and 636 (Evidence, block 7). Two limits remain: the Global Catalog ports 3268/3269 are above 1024, so no port policy protects them, and any account could bind 8080/8443 while the proxy's sockets are stopped (Long-term consequences).
5. **Socket activation needs proxy-specific configuration.** Caddy takes the sockets as `bind fd/3` (HTTP, redirect) and `bind fd/4` (HTTPS, in each site), with `auto_https disable_redirects`. It refused to start until HTTP/3 was disabled (`protocols h1 h2`), because a TCP socket cannot carry QUIC. Traefik matches each socket's `FileDescriptorName` to the entry point of the same name. Podman 5.4's quadlet does not handle `.socket` files, so they live in `~/.config/systemd/user/`.
6. **aardvark-dns 1.14 (Debian 13) keeps inherited sockets open.** When the socket-activated proxy is the first container on the network, aardvark-dns inherits the listening sockets and keeps them bound after the proxy stops. Switching proxies then failed with `Address already in use` (Evidence, block 10). This is upstream [podman#27854](https://github.com/podman-container-tools/podman/issues/27854), fixed in aardvark-dns 2.1.0 ([aardvark-dns#710](https://github.com/containers/aardvark-dns/pull/710)), which Debian 13 does not have. `proxy.yml` works around it: when the socket set changes it stops the proxy, ends aardvark-dns (netavark restarts it with the next container), then starts the new sockets. Restarting only the proxy *service*, for example on an image update, is not affected.
7. **Rootless units wait for the system `network-online.target`.** Quadlet makes every user unit depend on `podman-user-wait-network-online.service`, which polls `systemctl is-active network-online.target` for up to 90 s ([podman-systemd.unit(5)](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html)). If nothing pulls that target in, every boot and every new stack waits 90 s (seen in the lab: about 105 s to add a stack). `host.yml` pulls it into `multi-user.target` and starts it. Debian's `podman` package also lists `aardvark-dns` and `nftables` only as Recommends, and without them the first container failed (`nftables error: unable to execute nft`). `host.yml` installs them explicitly.
8. **Caddy's ACME solvers break requests on a shared socket; fixed with a bind-host filter.** With socket activation, a request to an *existing* site occasionally failed while a new certificate was issued. Errors were `tlsv1 alert no application protocol`, and after disabling TLS-ALPN-01, `wrong version number`: plain HTTP on the HTTPS port. `caddy adapt` showed the cause: the Caddyfile adapter sets `"challenges": {"bind_host": "fd/4"}`, so Caddy's challenge solvers accept on the same socket as the sites while they run (Evidence, block 10). The Caddyfile has no option to change that. The playbook renders the Caddyfile to JSON and sets the bind host to 127.0.0.1 inside the container. The HTTP-01 challenge is still answered by the fd/3 server. Before the fix: 3 of 2,570 requests failed during 8 issuances. After: 0 of 3,418 in a manual test and 0 of 10,243 in `issuance-under-load.sh` (Evidence, block 4). Renewals happen every ~60 days for every name, so without the fix every renewal would briefly break HTTPS for all sites on the host. Docker+Caddy does not need the filter, because it uses normal listeners.
9. **Single connection failures appeared on both runtimes during container changes and did not reproduce.** The final run had none (0 of 10,243 on Podman and 0 of 8,193 on Docker during issuance). The previous full run had 1 refused Docker connection in 8,215, and an earlier one 1 Podman connect timeout in about 16,000. A 2-minute baseline without changes had 0 failures in about 7,000 requests on each host, and repeated runs had none. These are isolated, differ from the systematic Finding 8, and are not attributed to either runtime.
10. **Docker + Compose needed none of the workarounds in Findings 3–8.** The price of Docker is the root daemon and its surroundings (Alternatives), not reliability.
11. **Reboot and idempotency on the recommended setup.** With Podman + Caddy and Docker + Caddy running, all routes answered 200 again within 6 s after both hosts restarted, client address intact. A second run of every playbook reported `changed=0` on both hosts (Evidence, block 8).
12. **Switching proxy needs routes for every stack.** In a run that started with Traefik and switched to Caddy, Caddy came up with no HTTPS sites, because route files had only been written while Caddy was the proxy. Connections then queued on the socket unanswered. `stack.yml` now writes the Caddy route file for every stack, whichever proxy runs.

## Evidence

Files 04–14, 16 and 17 in [`lab/004-container-platform/evidence/`](../../lab/004-container-platform/evidence/) were produced by `run-spike.sh` from an empty lab on 2026-12-21, on the code in this PR, and file 15 by `upstream-status.sh` the same day. Block 10 is the exception: historical output from before the fixes (see there).

Block 1: versions (`evidence/12-resources.txt`, `evidence/15-upstream.txt`):

```text
docker 29.10.2   Docker Compose version v5.8.1          (download.docker.com)
podman version 5.4.2   aardvark-dns 1.14.0-3   netavark 1.14.0-2   passt 0.0~git20250503.587980c-2+deb13u1
caddy image 2.11.9-alpine   traefik image v3.8   pebble 2.10.3
```

Block 2: every route with Traefik, then after switching to Caddy (`evidence/04-check-traefik.txt`, `evidence/07-check-caddy.txt`, identical content):

```text
client address of this machine on the lab network: 10.77.0.1/24
whoami.podman.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa X-Forwarded-For: 10.77.0.1
site.podman.lab.test     http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa
whoami.docker.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa X-Forwarded-For: 10.77.0.1
site.docker.lab.test     http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa
```

`verify=0` means curl verified the chain against Pebble's root only.

Block 3: add and remove `kuma` while the other stacks are under load, Podman + Caddy shown (`evidence/08-demo-podman-caddy.txt`). The other three runs end the same way:

```text
== containers before
proxy e4d87cea67d9 1797846200
site 868177a7cc1a 1797845957
whoami dd87da4042e1 1797845932
== add kuma (10:43:44.901225092)
host-podman                : ok=15   changed=6    unreachable=0    failed=0    skipped=8 ...
new stack answers: 302
kuma b976004ac5c3 1797846234
...
== remove kuma (10:44:08.335358563)
host-podman                : ok=14   changed=5    unreachable=0    failed=0    skipped=9 ...
removed stack answers: 000
== containers after
proxy e4d87cea67d9 1797846200
site 868177a7cc1a 1797845957
whoami dd87da4042e1 1797845932
== other stacks unchanged (diff of names, IDs, start times; empty means identical)
identical
== requests to the other stacks during add+remove
status 200: 565 of 565
```

```text
05-demo-podman-traefik.txt: identical   status 200: 906 of 906     (removed stack answers: 404)
05-demo-docker-traefik.txt: identical   status 200: 1040 of 1040   (removed stack answers: 404)
08-demo-docker-caddy.txt:   identical   status 200: 446 of 446     (removed stack answers: 000)
```

Block 4: five new certificates under load with Caddy (`evidence/16-issuance-podman-caddy.txt`, `evidence/16-issuance-docker-caddy.txt`):

```text
iss1-1797846296.podman.lab.test: new certificate, answers 200
...
iss5-1797846451.podman.lab.test: new certificate, answers 200
== requests to site.podman.lab.test during 5 issuances
status 200: 10243 of 10243

iss1-1797846489.docker.lab.test: new certificate, answers 200
...
iss5-1797846614.docker.lab.test: new certificate, answers 200
== requests to site.docker.lab.test during 5 issuances
status 200: 8193 of 8193
```

Block 5: real HTTP-01 validation of each new name (`evidence/13-acme-validations.txt`, 22 validations and 22 certificates in the run):

```text
09:38:55 Attempting to validate w/ HTTP: http://whoami.podman.lab.test:80/.well-known/acme-challenge/AZUwz459KjTRAkHzixM8pvTnFcAyz6rgAD3TM_aZjdU
... authz ... set VALID by completed challenge ...
... Issued certificate serial ... for order ...
```

Block 6: volumes after removing `kuma` without and with purge (`evidence/09-volumes.txt`, Docker names first, then Podman):

```text
== volumes after removal without purge
kuma_data  proxy_data  site_data  proxy-data  site-data  kuma-data
== volumes after removal with purge=true
proxy_data  site_data  proxy-data  site-data
```

Block 7: ports on the Podman host (`evidence/14-ports.txt`), then a restart and a reload of `nftables.service` and a manual load of its config (`evidence/17-nftables-reload.txt`):

```text
table inet freehold_ports {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		fib daddr type local tcp dport 80 redirect to :8080
		fib daddr type local tcp dport 443 redirect to :8443
	}
	chain output {
		type nat hook output priority dstnat; policy accept;
		fib daddr type local tcp dport 80 redirect to :8080
		fib daddr type local tcp dport 443 redirect to :8443
	}
}
LISTEN 0 4096 *:8080 *:* users:(("caddy",...),("conmon",...),("aardvark-dns",...),("systemd",pid=1127,fd=63))
== can the service account bind the DC's ports, or the proxy's high ports?
88 bind refused: Permission denied
389 bind refused: Permission denied
445 bind refused: Permission denied
636 bind refused: Permission denied
3268 bind allowed
8081 bind allowed
== forwarded traffic is not redirected
route on the client: 10.77.0.12 via 10.77.0.11 dev eth0 src 10.77.0.20 uid 0
forwarded via host-podman: whoami.docker.lab.test http=200 verify=0
redirect rules on host-podman that match only local destinations: 4

== the redirect survives nftables.service (Debian's config starts with 'flush ruleset')
flush ruleset
ExecStart=/usr/sbin/nft -f /etc/nftables.conf
ExecReload=/usr/sbin/nft -f /etc/nftables.conf
== systemctl restart nftables.service
table inet filter
table inet freehold_ports
active
whoami.podman.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa X-Forwarded-For: 10.77.0.1
whoami.docker.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa X-Forwarded-For: 10.77.0.1
== systemctl reload nftables.service
table inet filter
table inet freehold_ports
active
whoami.podman.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa X-Forwarded-For: 10.77.0.1
whoami.docker.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa X-Forwarded-For: 10.77.0.1
== manual 'nft -f /etc/nftables.conf' (systemd does not see it), then restart the redirect unit
table inet filter
table inet filter
table inet freehold_ports
```

Block 8: idempotency, reboot, resources and auto-update with Caddy running (`evidence/10-idempotency.txt`, `evidence/11-reboot.txt`, `evidence/12-resources.txt`):

```text
== second run of every playbook (idempotency)      host.yml, proxy.yml -e proxy=caddy, stack.yml x2
host-docker : ok=7 changed=0 ... failed=0          host-podman : ok=13 changed=0 ... failed=0
host-docker : ok=8 changed=0 ... failed=0          host-podman : ok=21 changed=0 ... failed=0
host-docker : ok=9 changed=0 ... failed=0          host-podman : ok=14 changed=0 ... failed=0   (x2)

all routes answer 200 again 6 s after the reboot was issued
whoami.podman.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 6818fa X-Forwarded-For: 10.77.0.1

== Docker host: daemons (RSS MiB)     54.2 containerd   99.4 dockerd   4 x ~8 docker-proxy
== Podman host: helpers (RSS MiB)     27.4 pasta   3.8 aardvark-dns   3 x ~2.4 conmon   0.7 catatonit
== containers                         proxy (Caddy) 13.72 MB on Podman, 15.88 MiB on Docker
== podman auto-update timer
NEXT                        LEFT LAST                        PASSED UNIT                     ACTIVATES
Tue 2026-12-22 00:07:09 UTC  14h Mon 2026-12-21 09:37:14 UTC      - podman-auto-update.timer podman-auto-update.service
== podman auto-update --dry-run                    (proxy.service absent: Caddy is pinned, no AutoUpdate)
whoami.service  ... docker.io/traefik/whoami:v1.11.0     registry    false
site.service    ... docker.io/library/nginx:1.29-alpine  registry    false
```

Block 9: upstream status and Debian candidates (`evidence/15-upstream.txt`):

```text
caddyserver/caddy                archived=False licence=Apache-2.0 v2.11.9 2026-11-05
traefik/traefik                  archived=False licence=MIT v3.8.3 2026-12-17
podman-container-tools/podman    archived=False licence=Apache-2.0 v6.2.1 2026-11-24
containers/aardvark-dns          archived=False licence=Apache-2.0 v2.1.0 2026-08-06
moby/moby                        archived=False licence=Apache-2.0 docker-v29.10.2 2026-12-10
containrrr/watchtower            archived=True licence=Apache-2.0 v1.7.1 2023-11-11
letsencrypt/pebble               archived=False licence=MPL-2.0 v2.10.3 2026-11-11
== aardvark-dns fd fix (PR #710)
close inherited file descriptors on startup merged 2026-06-23T17:59:52Z
== Debian 13 candidates, with trixie-backports enabled
podman 5.4.2+ds1-2+b2   netavark 1.14.0-2   aardvark-dns 1.14.0-3   docker.io 26.1.5+dfsg1-9+deb13u1+b1   caddy 2.6.2-12+deb13u1
```

Block 10: problems found on the way. These outputs are **historical**: they were captured by hand from earlier versions of the code, before the fixes now in the playbooks, and `run-spike.sh` does not reproduce them. Each can be reproduced by reverting the named fix:

```text
# Finding 3: rootless Podman with PublishPort=80:80/443:443 in proxy.container instead of socket units
== whoami.podman.lab.test
RemoteAddr: 10.89.0.3:48294
X-Forwarded-For: 10.89.0.3
== whoami.docker.lab.test
RemoteAddr: 172.18.0.2:56062
X-Forwarded-For: 10.77.0.1

# Finding 5: Caddy with socket activation before 'protocols h1 h2'
loading initial config: ... starting HTTP/3 QUIC listener: network 'fd' cannot handle HTTP/3 connections

# Finding 6: aardvark-dns holding the proxy's sockets after the proxy stopped (sockets were on 80/443 then)
LISTEN 0 4096 0.0.0.0:80  0.0.0.0:* users:(("aardvark-dns",pid=2601,fd=3))
LISTEN 0 4096 0.0.0.0:443 0.0.0.0:* users:(("aardvark-dns",pid=2601,fd=4))
proxy-web.socket: Failed to create listening socket (0.0.0.0:80): Address already in use

# Finding 7: the wait helper polling while nothing pulled in network-online.target, and podman without Recommends
ExecStart=/bin/sh -c 'until systemctl is-active network-online.target; do sleep 0.5; done'
host-podman sh[14216]: inactive   (repeated every 0.5 s until the unit started)
Error: netavark: nftables error: unable to execute nft: No such file or directory (os error 2)

# Finding 8: requests to an existing site during 8 issuances with Caddyfile-only config (3 of 2570 failed)
08:04:04.308331163 000 exit=35 TLS connect error: error:0A000460:SSL routines::tlsv1 alert no application protocol
#   after disable_tlsalpn_challenge, still with the adapter's bind host:
08:08:25.883655234 000 exit=35 TLS connect error: error:0A00010B:SSL routines::wrong version number
#   the adapter output that explains it:
"challenges": {"bind_host": "fd/4", "tls-alpn": {"disabled": true}}
#   with bind_host 127.0.0.1 (now done by tasks/caddy-render.yml): 10 issuances, requests: 3418, not 200: none

# Finding 4: the lab host before pinning the sysctl (Docker's container default), service account binds:
88 bind allowed   389 bind allowed   445 bind allowed   636 bind allowed
#   the first redirect rule without 'fib daddr type local' in prerouting (forward-check.sh):
		tcp dport 443 redirect to :8443
forwarded via host-podman: whoami.docker.lab.test http=000 verify=1   (host-podman's Caddy answered, wrong certificate)
#   the redirect unit with PartOf=nftables.service only, then 'systemctl reload nftables.service':
== restart
table inet filter
table inet freehold_ports
== reload
table inet filter
whoami.podman.lab.test   http=000 verify=0 no-cert
```

Lint of the lab code: `shellcheck` clean on all scripts, `yamllint` (CI rules) clean, and `ansible-lint` passed at the `production` profile ("Passed: 0 failure(s), 0 warning(s) in 23 files").

## Recommendation

**Run services as rootless Podman quadlets under a dedicated service account. Make Caddy the reverse proxy, socket-activated on high ports with an nftables redirect from 80/443, with one route file per stack written by Ansible.** Use the layout and playbooks in `lab/004-container-platform/` as the starting point for the real Ansible structure (#3).

Why this is the best long-term choice rather than the quickest:

- **Security of the host that matters most.** Docker was the smoother runtime in the lab, but it puts a root daemon on the host that may also be the customer's domain controller. With rootless Podman, a compromised Nextcloud or a vulnerable image ends up as the unprivileged `freehold` account. That account cannot bind the DC's privileged ports (Finding 4). Caddy with file routes adds another layer: the only internet-facing container cannot control the runtime, which Traefik's label discovery would require.
- **One source of truth.** Ansible already decides which stacks exist. Route files and quadlet files keep that decision in one place, reviewable in git.
- **Systemd-native operations.** Logs in journald, restart policies, boot ordering, `podman auto-update` with a timer, and no daemon to upgrade or babysit.
- **The costs are known and encoded.** Each problem the lab hit is fixed in `host.yml`, `proxy.yml`, `stack.yml` or `tasks/caddy-render.yml`, with a comment pointing to the cause, and each has a test in `run-spike.sh`.

What weighs against it, honestly: Docker needed none of the six workarounds, and on Debian 13 Docker CE gets security fixes faster than Podman. The recommendation accepts both because the root daemon on a DC host is the larger long-term risk. That only holds if #5 settles the patch-cadence question (Long-term consequences).

Concrete rules for later service tasks:

- One directory per stack (`~/.config/containers/systemd/<stack>/`) and one route file per stack (`~/proxy/config/sites/<stack>.caddy`, with `bind fd/4`). Volume names are prefixed with the stack name. Removal keeps volumes unless explicitly purged.
- The front container of a stack joins the shared `proxy` network. Databases and caches go on a stack-internal network (a `.network` quadlet in the stack directory) and never on `proxy`.
- Never publish ports from rootless containers that need the client address. Use socket activation. Never lower `ip_unprivileged_port_start`.
- Pin app images per minor version (as `nginx:1.29-alpine`) with `AutoUpdate=registry`, and let the daily `podman-auto-update.timer` follow them. Major upgrades go through Ansible and review. The proxy is the exception: Caddy is pinned to an exact version without auto-update, and each upgrade must pass `issuance-under-load.sh`, because the bind-host filter depends on the Caddyfile adapter.
- Do not enable an nftables configuration that touches the `freehold_ports` table. The redirect unit loads it again after every start, restart and reload of `nftables.service`. #3 owns the host firewall and must keep that order, and any tool or runbook that loads `/etc/nftables.conf` directly must restart `freehold-port-redirect.service` afterwards.
- Harden every container: `NoNewPrivileges=true` is in the templates. Each service task should also try `DropCapability=ALL` with only the capabilities it needs, and `ReadOnly=true` with explicit writable volumes, and record what the image needs.
- Every stack has a Caddy route file whichever proxy runs (Finding 12). After changing the route template, re-run `stack.yml` for each stack. The real structure in #3 should have one play that applies all stacks.

If #5 picks a distribution with a current Podman (Fedora/CentOS Stream family, or Debian 14 once released), the aardvark-dns workaround can be removed and the `podman_quadlet` module becomes usable.

## Long-term consequences

- **Upgrades:** Podman follows the base OS release. On Debian 13 that means Podman 5.4 until Debian 14. New quadlet features and upstream bug fixes (like aardvark-dns 2.1.0) arrive with the OS upgrade, not before. Each OS upgrade must be tested with the stack playbooks, and `run-spike.sh` is a ready-made smoke test for that. App images update daily through `podman-auto-update.timer` within a pinned minor tag. Caddy does not: it is pinned to an exact version, and each upgrade is an Ansible change that must pass `issuance-under-load.sh` because of the bind-host filter. That means Caddy security releases need someone to act; #7 should watch Caddy releases.
- **Security patching:** Debian gives Podman, netavark and aardvark-dns only limited security support (Go/Rust, fixes mostly through point releases). A container-runtime vulnerability may therefore stay unpatched on Debian 13 hosts for weeks. #5 must either accept that, pick a base OS with faster runtime updates, or take Podman from another source. Docker CE would patch faster but keeps the root daemon.
- **Backup/restore (#6):** volumes live in `~freehold/.local/share/containers/storage/volumes/`. Files inside are owned by subordinate UIDs (for example 100999), so backups must store numeric ownership and restores must run as root or through `podman unshare`. Configuration is fully reproducible from Ansible, so only volumes need backing up. The Caddy `proxy-data` volume holds certificates and the ACME account; losing it only means re-issuing them, which is subject to Let's Encrypt rate limits for many names.
- **Security:** container escapes land as an unprivileged user. Ports below 1024 stay root-only (kernel default, pinned), so the service account cannot take over Kerberos/LDAP/SMB ports (88, 389, 445, 464, 636) while samba is down. Remaining exposure:
  - The Global Catalog ports 3268/3269 are above 1024, so any local account can bind them while samba is not listening. This holds on any Linux host, with or without containers. #9 must handle it, for example by keeping samba always running or restricting those ports with nftables to samba's UID.
  - Any local account could bind 8080/8443 while the proxy's sockets are stopped and so receive web traffic, but nothing below 1024.
  - The service account controls all of its stacks, so it must have no password login.
  - Containers run with `NoNewPrivileges=true`. No security feature is disabled.
- **Monitoring:** every stack is a systemd unit with `Restart=always`, so crashes are restarted and visible as unit state (`systemctl --user --failed`, journald). That alone does not tell anyone. #7 must add an external HTTPS check per route (Uptime Kuma) and an alert on failed user units of the service account. Stacks whose image has a health command should also set `HealthCmd=` and `HealthOnFailure=kill` in the quadlet, so a hung app is restarted rather than only reported.
- **IPv6:** the socket units listen dual-stack (`ListenStream=8080`) and the nftables table is `inet`, so it covers IPv4 and IPv6. The lab network is IPv4-only, so the IPv6 path is untested.
- **Customer isolation:** handled at host level (one host per customer). Inside a host, stacks share the `proxy` network. Backends on internal networks are not reachable from other stacks.
- **Operating cost:** about 160 MiB less RAM than Docker's daemons, and no daemon restarts on upgrade. The ongoing costs are translating each upstream Compose example into quadlets (roughly one template per container, kept current when upstream changes its recommended deployment) and keeping the Caddy glue working across Caddy upgrades.
- **Handover:** the model is "systemd units for one user". Anyone who knows systemd can run `systemctl --user status <stack>` and `journalctl --user -u <stack>`, as `freehold` with `XDG_RUNTIME_DIR=/run/user/<uid>` set, which is how the playbooks and lab scripts do it. The rootless details (lingering, subuids, socket activation, the nftables redirect, the Caddy JSON render) are documented here and in comments in the playbooks. Docker knowledge transfers easily: the image and the volume concepts are the same.
- **Lock-in:** low. Images are OCI images that run unchanged on Docker. The quadlet files are the Podman-specific part and translate back to Compose mechanically. Caddy routes are a few lines per stack. Leaving would cost the templates, not the data.
- **Cost in three years:** at least one OS major upgrade with the Podman version jump it brings, maintenance of the Compose-to-quadlet translations, and regression tests of the Caddy glue on upgrades. Against that: no root daemon on DC hosts, and no third-party package repository to trust.

## Acceptance criteria

- [x] Compare Docker + Compose with Podman (quadlets): stability, rootless, systemd integration, Ansible support — evidence: Alternatives considered; Findings 1, 3–4, 6–7, 9–11; Evidence blocks 1, 3, 7, 8, 9, 10 (both runtimes run the same stacks with Ansible, `changed=0` on re-run, 6 s reboot recovery, Podman's issues found and fixed, Debian's security-support limits)
- [x] Compare Traefik vs Caddy as reverse proxy with automatic TLS — evidence: Alternatives considered; Findings 2, 5, 8, 12; Evidence blocks 2, 4, 5 (22 certificates issued via real HTTP-01 by both proxies on both runtimes; Caddy's solver issue under socket activation found, fixed, and tested with 0 of 10,243 failed requests)
- [x] Show adding and removing one service (stack) without touching the others — evidence: Finding 1; Evidence blocks 3 and 6 (all four combinations: other containers' IDs and start times identical, 0 failed requests out of 446–1040 per run, volumes kept unless purged); reproducible with `demo-add-remove.sh`
- [x] Write-up in docs/spikes/ with a recommendation — evidence: this file, section Recommendation (rootless Podman quadlets + socket-activated Caddy on high ports with nftables redirect and per-stack route files)

## Open questions

- **Base OS and patch cadence (#5):** Debian 13 works, but its Podman lags upstream by a major version and gets only limited security support. A distribution with a current, well-patched Podman removes the aardvark-dns workaround and the patch-cadence concern.
- **Global Catalog ports (#9):** 3268/3269 are unprivileged on any Linux host. Decide how samba keeps them (always running, or an nftables restriction to samba's UID).
- **Caddy bind host upstream:** the Caddyfile adapter copies a site's `bind` address into the ACME solvers' bind host, with no override. Worth reporting upstream; if Caddy adds an option, the filter can go.
- **Multi-container stacks:** the stacks tested were single-container. Nextcloud (#23) will be the first stack with app + database + cache, and should confirm the per-stack internal network pattern (or a `.pod` quadlet) and how to translate an upstream Compose file.
- **HTTP/3 and IPv6:** socket activation serves h1/h2. A `ListenDatagram=8443` socket plus a UDP redirect for QUIC is untested, and so is the IPv6 path.
- **Rootless Docker** and **Traefik's file provider** were not lab-tested (see Alternatives). Each is the next thing to test if its trade-off becomes preferable.
