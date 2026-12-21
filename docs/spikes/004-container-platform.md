# Container platform: rootless Podman with quadlets, Caddy as reverse proxy

Issue: #4

## Question

How should Freehold run its containerised services (Keycloak, Nextcloud, Euro-Office, monitoring, ...) so that each service can be added to or removed from one customer's host without touching the others? Concretely:

1. Docker Engine + Compose, or Podman with quadlets (systemd units)? Judged on stability, rootless operation, systemd integration and Ansible support.
2. Traefik or Caddy as the reverse proxy that terminates TLS with automatically issued certificates?
3. What does a "stack" look like on disk, and can one be added and removed while the rest keeps serving?

The answer fixes the layout that every later service task (#7, #22, #23, #24) builds on, and feeds the decision on what goes in the base image (#5).

## Context

- Each customer gets its own host(s). Every stack on a host belongs to the same customer, so the isolation that matters most is **container → host**, not stack → stack. The host may also run the Samba AD DC natively (#5, #9): a container escape that ends as root on that host is a domain compromise.
- Small team, everything as Ansible code, and the repo is public. The setup must be operable and handed over without tribal knowledge.
- The base OS is not decided yet (#5). Debian 13 "trixie" was used as the likely candidate; where results depend on the distribution this write-up says so.
- Services must see the real client address: Nextcloud's brute-force protection, Keycloak's audit log and any fail2ban-style blocking depend on it.
- The Proxmox lab (#2) does not exist yet, so the lab ran on a workstation with Debian 13 hosts simulated as systemd containers (see Setup).

## Alternatives considered

### Docker Engine + Docker Compose (rootful)

One `compose.yaml` per stack, managed with `docker compose` through `community.docker.docker_compose_v2`.

- Pro: Compose is the format upstream projects publish (Nextcloud, Keycloak, Collabora, OnlyOffice/Euro-Office examples), so a service is often a copy-and-adapt job.
- Pro: worked first time in the lab, including client-IP preservation (iptables DNAT) and reboot recovery.
- Pro: current versions from Docker's own apt repository (29.10.2 / Compose v5.8.1 in the lab).
- Con: a root daemon. Anyone in the `docker` group, any process with the socket, and any container escape is root on the host ([Docker: daemon attack surface](https://docs.docker.com/engine/security/#docker-daemon-attack-surface)). On a host that also runs the DC, that is the whole domain.
- Con: Debian's own `docker.io` is 26.1.5, three major versions behind, so production depends on a third-party apt repository (download.docker.com) and its signing key.
- Con: Docker writes its own firewall rules that bypass ufw and are hard to override ([Docker: packet filtering and firewalls](https://docs.docker.com/engine/network/packet-filtering-firewalls/)).
- Con: no built-in image update mechanism. The common add-on, Watchtower, is archived (Evidence, block 8).
- Con: `dockerd` + `containerd` hold about 160 MiB of RAM before any container runs (Evidence, block 7).

### Rootless Podman + quadlets (recommended)

Each stack is a directory of quadlet files (`.container`, `.network`, `.volume`, `.pod`) under the service account's `~/.config/containers/systemd/<stack>/`. Podman's systemd generator turns them into ordinary user units.

- Pro: rootless by default. Containers run in a user namespace owned by the unprivileged `freehold` account, so an escape lands as that account, not as root.
- Pro: no daemon. Each container is a normal systemd service with journald logs, `Restart=`, dependencies and boot ordering, plus built-in `podman auto-update` with a systemd timer (Evidence, block 7).
- Pro: in Debian main, so there is no third-party repository, and Debian's security team supports it for the release's lifetime.
- Pro: Ansible support needs nothing special: `template` + `systemd_service` (scope user) works with every Podman version. `containers.podman` adds `podman_volume`, `podman_container` and others.
- Con: Debian 13 ships Podman 5.4.2 while upstream is at 6.2.1, and trixie-backports has nothing newer (Evidence, block 8). Upstream fixes reach Debian hosts only with the next Debian release. The `podman_quadlet` Ansible module needs `podman quadlet`, which 5.4 does not have.
- Con: several sharp edges, each found and solved in code here (Findings 3–6): client IP lost without socket activation, an aardvark-dns socket leak, a 90 s start delay without `network-online.target`, and missing Recommends.
- Con: upstream projects publish Compose, not quadlets, so every service needs a translation. That is ongoing work. [podlet](https://github.com/containers/podlet) (MPL-2.0) can generate a first draft.

### Rootless Docker (considered, not lab-tested)

Docker's rootless mode runs a per-user `dockerd` under RootlessKit.

- Pro: keeps Compose files unchanged while removing the root daemon.
- Con: it is a secondary mode of Docker with its own caveats. Port forwarding does not keep the client address by default and needs a different port driver ([Docker: rootless troubleshooting](https://docs.docker.com/engine/security/rootless/troubleshoot/)). It still runs a daemon per user and still lacks systemd-native units. It also needs the same third-party repository.
- Not tested in the lab: it combines Podman's operational cost (user sessions, port drivers) with Docker's (daemon, external repository) without the systemd integration. If the owner prefers Compose compatibility over systemd integration, this is the one to test next.

### Reverse proxy: Caddy with one file per stack (recommended)

The Caddyfile does `import /etc/caddy/sites/*.caddy`. Ansible writes `sites/<stack>.caddy` and runs `caddy reload` (graceful, no restart).

- Pro: the proxy needs no access to the container runtime. Routes are plain files that Ansible owns, and the proxy has no power over the containers.
- Pro: automatic TLS with HTTP-01 worked on both runtimes, including through socket activation (Evidence, block 4).
- Pro: graceful reload: 0 failed requests to other stacks while routes were added and removed (Evidence, block 3).
- Pro: Apache-2.0, a single static binary in an official image.
- Con: routes are not discovered. A stack needs its route file, which here is one template that the same playbook already writes.
- Con: with socket activation, HTTP/3 needs an extra `ListenDatagram` socket. This lab serves h1 and h2 only (Finding 4).

### Reverse proxy: Traefik with container labels

Traefik watches the runtime API and builds routes from container labels.

- Pro: routes are discovered automatically from labels. Rich middleware (forward auth, rate limits).
- Pro: worked on both runtimes. Supports socket activation through `FileDescriptorName` matching entry point names (Evidence, block 4).
- Con: label discovery needs the runtime socket inside an internet-facing container. With Docker that is root on the host. With rootless Podman it is full control of every stack of the service account, plus an extra `podman system service` process (about 58 MiB, Evidence, block 7).
- Con: Ansible already knows every stack because it writes the files, so discovery adds a second source of truth without removing work.
- Note: a Traefik file provider (watched directory) would avoid the socket, but then Traefik loses its main advantage and becomes a heavier Caddy.

## Setup

All code is in [`lab/004-container-platform/`](../../lab/004-container-platform/). `run-spike.sh OUTDIR` rebuilds everything below from an empty lab and writes the evidence files.

- Workstation: Arch Linux, Docker 29.10.2. Ansible core 2.22.1 in a venv. Collections pinned in `ansible/requirements.yml`: community.docker 5.4.2, containers.podman 1.21.2, ansible.posix.
- `lab.sh up` creates the network `freehold-lab` (10.77.0.0/24) with:
  - `pebble` 2.10.3 (10.77.0.2): Let's Encrypt's test ACME server, which performs real HTTP-01 validation.
  - `challtestsrv` 2.10.3 (10.77.0.3): DNS for `*.lab.test`.
  - `host-podman` (10.77.0.11) and `host-docker` (10.77.0.12): Debian 13 containers booting systemd as PID 1 (`host/Containerfile`). They run privileged only so a runtime can nest inside. That is a lab shortcut, not a production setting. Two lab units stand in for what a VM already has: `/` as a shared mount, and a provider for `network-online.target`.
- `ansible/host.yml`:
  - Podman host: Podman 5.4.2 from Debian with `uidmap passt aardvark-dns nftables catatonit dbus-user-session`. Service account `freehold` with lingering on. `net.ipv4.ip_unprivileged_port_start=80`. `network-online.target` pulled into boot.
  - Docker host: Docker CE 29.10.2 + Compose plugin from download.docker.com.
- `ansible/proxy.yml -e proxy=caddy|traefik` deploys the proxy as its own stack. On Podman, ports 80/443 are user socket units (`proxy.socket` for Caddy, `proxy-web.socket` + `proxy-websecure.socket` for Traefik), handed to the container by systemd.
- `ansible/stack.yml -e stack=NAME [-e state=absent] [-e purge=true]` adds or removes one stack defined in `ansible/stacks/NAME.yml`. Test stacks: `whoami` (traefik/whoami), `site` (nginx with a volume), `kuma` (Uptime Kuma 2 with a volume, the stack that is added and removed).
- Layout produced on the hosts:

```text
Podman (rootless, user freehold)                Docker (rootful)
~/.config/containers/systemd/proxy/             /srv/freehold/proxy/compose.yaml
    proxy.network  proxy.container              /srv/freehold/proxy/config/{Caddyfile|traefik.yml, sites/}
~/.config/containers/systemd/<stack>/<stack>.container
~/.config/systemd/user/proxy*.socket            /srv/freehold/stacks/<stack>/compose.yaml
~/proxy/config/{Caddyfile|traefik.yml, sites/<stack>.caddy, kind}
volumes: <stack>-<name> (podman volume)          volumes: <stack>_<name> (compose project volume)
```

- `check.sh` checks every route: HTTPS status, certificate verified against Pebble's root, issuer, and the `X-Forwarded-For` the app receives.
- `demo-add-remove.sh HOST STACK` records the names, IDs and start times of all containers, starts a request loop (about 7 requests/s) against the stacks already running, adds the stack, waits for it to answer, removes it, then diffs the container list and counts non-200 responses.

## Findings

1. **Adding and removing a stack leaves the others untouched, in all four combinations.** For each runtime/proxy pair, `kuma` was added (new certificate issued) and removed while the loop hit `whoami` and `site`. Container IDs and start times of the proxy and the other stacks were identical before and after, and every request returned 200: 1402/1402 (Podman+Caddy), 1376/1376 (Docker+Caddy), 342/342 (Podman+Traefik), 386/386 (Docker+Traefik) (Evidence, block 3). Volumes are kept on removal and deleted only with `purge=true` (Evidence, block 5). Adding a stack took about 20 s, plus about 70 s for the first image pull on either runtime.
2. **Both proxies issue certificates automatically on both runtimes.** Every route served a certificate from the Pebble intermediate that verified against the run's root, with Caddy and with Traefik (Evidence, block 2). Names that had never been validated (`fresh1` with Caddy, `fresh2` with Traefik) went through a real HTTP-01 challenge on the rootless, socket-activated host (Evidence, block 4).
3. **Rootless Podman loses the client address unless the proxy is socket-activated.** With `PublishPort=80:80` on a bridge network, Podman's rootless port forwarder rewrites the source, and the app saw the proxy network's address (`X-Forwarded-For: 10.89.0.3`) while Docker passed the real one (`10.77.0.1`) (Evidence, block 6). With systemd socket units owning 80/443 and handing them into the container, both proxies see the real client. The playbook therefore never publishes ports on Podman.
4. **Socket activation needs proxy-specific configuration.** Caddy takes the sockets as `bind fd/3` (HTTP, redirect) and `default_bind fd/4` (HTTPS) with `auto_https disable_redirects`. It refused to start until HTTP/3 was disabled (`protocols h1 h2`), because a TCP socket cannot carry QUIC. Traefik matches each socket's `FileDescriptorName` to the entry point of the same name. Podman 5.4's quadlet does not handle `.socket` files, so they live in `~/.config/systemd/user/`.
5. **aardvark-dns 1.14 (Debian 13) keeps inherited sockets open.** When the socket-activated proxy is the first container on the network, aardvark-dns inherits the listening sockets and keeps ports 80/443 bound after the proxy stops. Switching proxies then failed with `Address already in use` (Evidence, block 6). This is upstream [podman#27854](https://github.com/podman-container-tools/podman/issues/27854), fixed in aardvark-dns 2.1.0 ([aardvark-dns#710](https://github.com/containers/aardvark-dns/pull/710)), which Debian 13 does not have. `proxy.yml` works around it: when the socket set changes it stops the proxy, ends aardvark-dns (netavark restarts it with the next container), then starts the new sockets. Restarting only the proxy *service*, for example on an image update, is not affected, because the systemd sockets stay the same.
6. **Rootless units wait for the system `network-online.target`.** Quadlet makes every user unit depend on `podman-user-wait-network-online.service`, which polls `systemctl is-active network-online.target` for up to 90 s ([podman-systemd.unit(5)](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html)). If nothing pulls that target in, every boot and every new stack waits 90 s (seen in the lab: about 105 s to add a stack). `host.yml` now pulls it into `multi-user.target` and starts it. Debian's `podman` package also lists `aardvark-dns` and `nftables` only as Recommends, and without them the first container failed (`nftables error: unable to execute nft`). `host.yml` installs them explicitly.
7. **Docker + Compose had no such problems.** Everything worked on the first attempt, including client addresses and reboot recovery. The price is the root daemon and its surroundings (Alternatives), not reliability.
8. **Reboot and idempotency.** After restarting both hosts, all routes answered 200 again within 7 s, client address intact (Evidence, block 7). A second run of every playbook reported `changed=0` on both hosts (Evidence, block 7).
9. **Caddy versus Traefik, operationally.** Caddy rejects TLS for unknown names (the removed stack answers `000`), while Traefik serves its default certificate and a 404. Memory was similar for the two proxies (about 27–29 MiB each). Traefik on Podman additionally keeps the Podman API service running (about 58 MiB). Both reloaded routes without dropping requests.

## Evidence

Full outputs are in [`lab/004-container-platform/evidence/`](../../lab/004-container-platform/evidence/), produced by `run-spike.sh` from an empty lab on 2026-12-20. The reboot test (block 7) was repeated on 2026-12-21 because the workstation suspended during the first run, which made its timing meaningless.

Block 1: versions (`evidence/12-resources.txt`, and `apt-cache policy` in a plain Debian 13 container):

```text
docker 29.10.2                 (download.docker.com; Debian 13 docker.io candidate: 26.1.5+dfsg1-9+deb13u1)
Docker Compose version v5.8.1
podman version 5.4.2           (Debian 13; upstream latest v6.2.1, 2026-11-24)
aardvark-dns 1.14.0-3   netavark 1.14.0-2   passt 0.0~git20250503.587980c-2+deb13u1
caddy image 2.11-alpine (v2.11.9)   traefik image v3.8   pebble 2.10.3
```

Block 2: every route with Caddy, then with Traefik (`evidence/04-check-caddy.txt`, `evidence/07-check-traefik.txt`):

```text
client address of this machine on the lab network: 10.77.0.1/24
whoami.podman.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 647421 X-Forwarded-For: 10.77.0.1
site.podman.lab.test     http=200 verify=0 issuer=CN=Pebble Intermediate CA 647421
whoami.docker.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 647421 X-Forwarded-For: 10.77.0.1
site.docker.lab.test     http=200 verify=0 issuer=CN=Pebble Intermediate CA 647421
```

(The Traefik file has the same content. `verify=0` means curl verified the chain against Pebble's root only.)

Block 3: add and remove `kuma` while the other stacks are under load, Podman + Caddy shown (`evidence/05-demo-podman-caddy.txt`). The other three runs end the same way:

```text
== containers before
proxy 00c9db47d78b 1797805217
site 4fb84faa580f 1797805267
whoami af44db26b35e 1797805240
== add kuma (23:21:25.346243054)
host-podman                : ok=11   changed=5    unreachable=0    failed=0    skipped=7 ...
new stack answers: 302
kuma dba79eddd0da 1797805364
proxy 00c9db47d78b 1797805217
...
== remove kuma (23:22:54.279363793)
host-podman                : ok=10   changed=4    unreachable=0    failed=0    skipped=8 ...
removed stack answers: 000
== other stacks unchanged (diff of names, IDs, start times; empty means identical)
identical
== requests to the other stacks during add+remove
status 200: 1402 of 1402
```

```text
05-demo-docker-caddy.txt:   identical   status 200: 1376 of 1376   (removed stack answers: 000)
08-demo-podman-traefik.txt: identical   status 200: 342 of 342     (removed stack answers: 404)
08-demo-docker-traefik.txt: identical   status 200: 386 of 386     (removed stack answers: 404)
```

Block 4: HTTP-01 for never-validated names through the socket-activated rootless proxy (Pebble log, Caddy then Traefik):

```text
Attempting to validate w/ HTTP: http://fresh1.podman.lab.test:80/.well-known/acme-challenge/pvyUloKwLEO60bpghb-IPdRGpiWe0QGUFwmzV2Dq1...
authz rw0Vivr7Sp0WyqytdDmLMXrc6UPE5M6v9CMVi2AimSs set VALID by completed challenge hhH8tJIM5uMj_igOwz6I_u-S_ZrE4WsRtflKnpy7YTU
fresh1: 200 verify=0
Attempting to validate w/ HTTP: http://fresh2.podman.lab.test:80/.well-known/acme-challenge/RF8Qi2jSFlnd48uvRVW9o...
authz kSEHq-U0NxmLzJe7C4hPTsd8oeIfO4v1NuDdmsDv-io set VALID by completed challenge Pqh23wdedrRaoD0XULsdgreFsrXN_p...
fresh2: 200 verify=0
```

Block 5: volumes after removing `kuma` without and with purge (`evidence/09-volumes.txt`, Docker names first, then Podman):

```text
== volumes after removal without purge
kuma_data  proxy_data  site_data  proxy-data  site-data  kuma-data
== volumes after removal with purge=true
proxy_data  site_data  proxy-data  site-data
```

Block 6: problems found on the way, before the fixes now in the playbooks:

```text
# Rootless Podman with PublishPort=80:80/443:443 in proxy.container instead of socket units (Finding 3), whoami's view:
== whoami.podman.lab.test
RemoteAddr: 10.89.0.3:48294
X-Forwarded-For: 10.89.0.3
== whoami.docker.lab.test
RemoteAddr: 172.18.0.2:56062
X-Forwarded-For: 10.77.0.1

# Caddy with socket activation before 'protocols h1 h2' (Finding 4):
loading initial config: ... starting HTTP/3 QUIC listener: network 'fd' cannot handle HTTP/3 connections

# aardvark-dns holding the proxy's sockets after the proxy stopped (Finding 5):
LISTEN 0 4096 0.0.0.0:80  0.0.0.0:* users:(("aardvark-dns",pid=2601,fd=3))
LISTEN 0 4096 0.0.0.0:443 0.0.0.0:* users:(("aardvark-dns",pid=2601,fd=4))
proxy-web.socket: Failed to create listening socket (0.0.0.0:80): Address already in use

# The 90 s wait (Finding 6): the generated helper, polling while nothing pulled in the target
ExecStart=/bin/sh -c 'until systemctl is-active network-online.target; do sleep 0.5; done'
host-podman sh[14216]: inactive   (repeated every 0.5 s from 22:08:52 until the unit started)

# Debian's podman without its Recommends (Finding 6):
Error: netavark: nftables error: unable to execute nft: No such file or directory (os error 2)
```

Block 7: reboot, idempotency, resources and auto-update (`evidence/11-reboot.txt`, `evidence/10-idempotency.txt`, `evidence/12-resources.txt`):

```text
all routes answer 200 again 7 s after the reboot was issued
whoami.podman.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 647421 X-Forwarded-For: 10.77.0.1
whoami.docker.lab.test   http=200 verify=0 issuer=CN=Pebble Intermediate CA 647421 X-Forwarded-For: 10.77.0.1

== second run of every playbook (idempotency)      host.yml, proxy.yml, stack.yml x2
host-docker : ok=6  changed=0 ... failed=0          host-podman : ok=7  changed=0 ... failed=0
host-docker : ok=8  changed=0 ... failed=0          host-podman : ok=17 changed=0 ... failed=0
host-docker : ok=8  changed=0 ... failed=0          host-podman : ok=9  changed=0 ... failed=0

== Docker host: daemons (RSS MiB)         == Podman host: helpers of user freehold (RSS MiB)
  60.3 containerd                            27.3 pasta   4.0 aardvark-dns   3 x 2.4 conmon
 102.3 dockerd                               57.9 podman  (API service, only for Traefik discovery)
 4 x ~8 docker-proxy
== podman auto-update --dry-run
proxy.service   ... docker.io/library/traefik:v3.8       registry    false
whoami.service  ... docker.io/traefik/whoami:v1.11.0     registry    false
site.service    ... docker.io/library/nginx:1.29-alpine  registry    false
```

Block 8: upstream status (GitHub API, 2026-12-20) and Debian backports:

```text
containrrr/watchtower    archived=True  last release v1.7.1 2023-11-11
caddyserver/caddy        Apache-2.0  v2.11.9  2026-11-05
traefik/traefik          MIT         v3.8.3   2026-12-17
podman-container-tools/podman (was containers/podman)   v6.2.1  2026-11-24
containers/aardvark-dns  v2.1.0 2026-08-06 (contains the fd fix, PR #710 merged 2026-06-23)
trixie-backports candidates: aardvark-dns 1.14.0-3, netavark 1.14.0-2, podman 5.4.2+ds1-2+b2  (nothing newer)
```

Lint of the lab code: `shellcheck` clean on all scripts, `yamllint` (CI rules) clean on `lab/`, and `ansible-lint` passed at the `production` profile ("Passed: 0 failure(s), 0 warning(s) in 19 files").

## Recommendation

**Run services as rootless Podman quadlets under a dedicated service account. Make Caddy the reverse proxy, socket-activated, with one route file per stack written by Ansible.** Use the layout and playbooks in `lab/004-container-platform/` as the starting point for the real Ansible structure (#3).

Why this is the best long-term choice rather than the quickest:

- **Security of the host that matters most.** Docker was the smoother runtime in the lab, but it puts a root daemon on the host that may also be the customer's domain controller. With rootless Podman, a compromised Nextcloud or a vulnerable image ends up as the unprivileged `freehold` account. Caddy with file routes adds a second layer: the only internet-facing container cannot control the runtime, which Traefik's label discovery would require.
- **One source of truth.** Ansible already decides which stacks exist. File routes and quadlet files keep that decision in one place, reviewable in git. Label discovery would add a second place.
- **Systemd-native operations.** Logs in journald, restart policies, boot ordering, `podman auto-update` with a timer, and no daemon to upgrade or babysit.
- **The costs are known and encoded.** Each Podman problem the lab hit is fixed in `host.yml`/`proxy.yml` with a comment pointing to the cause: socket activation, the aardvark-dns workaround, `network-online.target`, explicit packages.

Concrete rules for later service tasks:

- One directory per stack (`~/.config/containers/systemd/<stack>/`), one route file per stack (`~/proxy/config/sites/<stack>.caddy`). Volume names are prefixed with the stack name. Removal keeps volumes unless explicitly purged.
- The front container of a stack joins the shared `proxy` network. Databases and caches go on a stack-internal network (a `.network` quadlet in the stack directory) and never on `proxy`.
- Never publish ports from rootless containers that need the client address. Use socket activation.
- Pin image tags per minor version (as `caddy:2.11-alpine`) and let `podman auto-update` follow them. Major upgrades go through Ansible and review.

If #5 picks a distribution with a current Podman (Fedora/CentOS Stream family, or Debian 14 once released), the aardvark-dns workaround can be removed and the `podman_quadlet` module becomes usable.

## Long-term consequences

- **Upgrades:** Podman follows the base OS release. On Debian 13 that means Podman 5.4 until Debian 14, with security fixes only. New quadlet features and upstream bug fixes (like aardvark-dns 2.1.0) arrive with the OS upgrade, not before. Each OS upgrade must be tested with the stack playbooks, and `run-spike.sh` is a ready-made smoke test for that. Images update through `podman auto-update` within a pinned tag. Caddy updates the same way.
- **Backup/restore (#6):** volumes live in `~freehold/.local/share/containers/storage/volumes/`. Files inside are owned by subordinate UIDs (for example 100999), so backups must store numeric ownership and restores must run as root or through `podman unshare`. Configuration is fully reproducible from Ansible, so only volumes need backing up. The Caddy `proxy-data` volume holds certificates and the ACME account; losing it only means re-issuing them, which is subject to Let's Encrypt rate limits for many names.
- **Security:** container escapes land as an unprivileged user. Two deliberate trade-offs remain. `net.ipv4.ip_unprivileged_port_start=80` lets any local account bind ports 80+, which is acceptable on a single-purpose host with no interactive users. The service account controls all of its stacks, so it must have no password login. No security feature is disabled.
- **Customer isolation:** handled at host level (one host per customer). Inside a host, stacks share the `proxy` network. Backends on internal networks are not reachable from other stacks.
- **Operating cost:** about 160 MiB less RAM than Docker's daemons, and no daemon restarts on upgrade. The ongoing cost is translating each upstream Compose example into quadlets, roughly one template per container, and keeping those translations current when upstream changes its recommended deployment.
- **Handover:** the model is "systemd units for one user". Anyone who knows systemd can run `systemctl --user status <stack>` and `journalctl --user -u <stack>` (as `freehold` with `XDG_RUNTIME_DIR=/run/user/<uid>` set, which is how the playbooks and lab scripts do it). The rootless details (lingering, subuids, socket activation) are documented here and in comments in the playbooks. Docker knowledge transfers easily: the image and the volume concepts are the same.
- **Lock-in:** low. Images are OCI images that run unchanged on Docker. The quadlet files are the Podman-specific part and translate back to Compose mechanically. Caddy routes are four lines per stack. Leaving would cost the templates, not the data.
- **Cost in three years:** at least one OS major upgrade with the Podman version jump it brings, plus maintenance of the Compose-to-quadlet translations. Against that: no root daemon to patch in emergencies, and no third-party package repository to trust.

## Acceptance criteria

- [x] Compare Docker + Compose with Podman (quadlets): stability, rootless, systemd integration, Ansible support — evidence: Alternatives considered; Findings 1, 3–8; Evidence blocks 1, 3, 6, 7, 8 (both runtimes run the same stacks with Ansible, `changed=0` on re-run, 7 s reboot recovery, the four Podman issues found and fixed)
- [x] Compare Traefik vs Caddy as reverse proxy with automatic TLS — evidence: Alternatives considered; Findings 2, 4, 9; Evidence blocks 2 and 4 (certificates issued via HTTP-01 by both proxies on both runtimes, including socket-activated rootless)
- [x] Show adding and removing one service (stack) without touching the others — evidence: Finding 1; Evidence blocks 3 and 5 (all four combinations: other containers' IDs and start times identical, 0 failed requests out of 342–1402 per run, volumes kept unless purged); reproducible with `demo-add-remove.sh`
- [x] Write-up in docs/spikes/ with a recommendation — evidence: this file, section Recommendation (rootless Podman quadlets + socket-activated Caddy with per-stack route files)

## Open questions

- **Base OS (#5):** Debian 13 works, but its Podman lags upstream by a major version. A distribution with a current Podman removes the aardvark-dns workaround. That trade-off belongs in #5.
- **Multi-container stacks:** the stacks tested were single-container. Nextcloud (#23) will be the first stack with app + database + cache, and should confirm the per-stack internal network pattern (or a `.pod` quadlet) and how to translate an upstream Compose file.
- **HTTP/3:** socket activation serves h1/h2. Adding a `ListenDatagram=443` socket for QUIC is untested.
- **Rootless Docker** was not lab-tested (see Alternatives). It is worth testing only if Compose compatibility is later judged more important than systemd integration.
