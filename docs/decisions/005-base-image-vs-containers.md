# What goes in the base image and what runs in containers

Issue: #5
Status: Proposed

## Context

Every Freehold host needs a clear answer to "is this component part of the operating system, or a container?" The answer decides who patches it, how it is backed up, and what an attacker gets if it is compromised. The working hypothesis was: Samba AD DC, VPN, restic and the monitoring agent run natively, everything else in containers.

This builds on two spikes:

- [Spike #4](../spikes/004-container-platform.md) chose rootless Podman quadlets under an unprivileged `freehold` account, with Caddy as reverse proxy. It left the base OS and its slow runtime patches to this decision.
- [Spike #9](../spikes/009-samba-ad-dc-native-vs-container.md) showed that a containerised DC needs host root and `CAP_SYS_ADMIN`, so it gains no isolation, and recommended the native package.

Restic, VPN and the monitoring agent had not been tested, so this decision tested them ([lab](../../lab/005-base-vs-containers/)).

Not decided here: which VPN product (#15), one or several VMs per customer (#31), and where the DC runs (#12).

## Options considered

### A. Split by what the component needs from the host (chosen)

A component is native if it needs host privileges or must work when the container platform is down. Everything else is a rootless container.

- Pro: internet-facing applications never run as host root, and an escape lands as the `freehold` account.
- Pro: the parts needed to recover a host do not depend on the part that may be broken.
- Pro: the native list is short, and every component on it is a Debian package patched by `unattended-upgrades`, except possibly the VPN client (#15).
- Con: two ways to upgrade and back up, both of which must be documented and monitored.

### B. Everything in containers, including Samba, VPN, restic and the agent

- Pro: one packaging format and one upgrade mechanism.
- Con: does not work rootless. WireGuard could not create its interface, and restic could not read root-owned data (Evidence, block 1). Spike #9 found the same for Samba. All three would need containers running as host root, which adds packaging but almost no isolation.
- Con: a monitoring agent in a container goes silent with the platform it should report on (Evidence, block 4).

### C. Everything native, including Keycloak, Nextcloud and databases

- Pro: one mechanism, no container runtime to patch, no image translation.
- Con: Debian 13 packages neither Keycloak nor Nextcloud, so each would need its own upstream installer and update routine.
- Con: applications would share the host's PHP, Java and PostgreSQL versions, so one application's requirement can block another's upgrade or the OS upgrade.
- Con: removing a service cleanly is harder, and a compromised service sees the host's file system. Spike #4 showed that stacks can be added and removed without touching the others.

### D. An image-based OS (Fedora CoreOS or bootc) with everything layered on top

- Pro: atomic OS updates with rollback, and a current Podman.
- Con: the DC is the most critical native component, and the RHEL family does not package one (Evidence, block 5). Fedora does, but each release is supported for only about 13 months, which means a yearly OS upgrade of every customer's DC.
- Con: Freehold would have to build, test and distribute OS images. That is a lot of upkeep for a small team. Assessed from documentation and package data, not lab-tested.

### Base OS for option A

| | Samba AD DC package | Podman | Assessment |
|---|---|---|---|
| **Debian 13 (chosen)** | 4.22, in the security archive | 5.4.2, limited security support, known CVEs open | Best for the DC, weakest for the runtime |
| Ubuntu 26.04 LTS | 4.23, in `universe` | 5.7.0, in `universe` | Newer Podman, but no better patched: CVE-2026-57231 is "needed" there too. Canonical's full coverage of `universe` needs an Ubuntu Pro subscription |
| AlmaLinux 10 | not packaged | 6.1.4 | Best runtime, but no DC |
| Fedora 45 | 4.25 | 6.2.1 | Current in both, but short-lived releases |

## Decision

**Option A on Debian 13.** The rule for every current and future component:

> Run it natively only if it (1) needs root or kernel privileges on the host, or (2) must work when the container platform is down. Otherwise run it as a rootless container.

This confirms the hypothesis, with three clarifications: the VPN is split into data plane and control plane, databases belong to their stack, and the monitoring servers are containers even though the agent is native.

### Native components

| Component | Why native | Source |
|---|---|---|
| Kernel, systemd, OpenSSH, chrony | the host itself; chrony also signs time for AD clients | Debian |
| nftables | host firewall and the 80/443 redirect | Debian |
| Samba AD DC | needs host root and `CAP_SYS_ADMIN` (#9) | Debian security archive |
| VPN data plane (WireGuard interface or the client chosen in #15) | creates interfaces in the host's network; must work to reach a broken host | Debian for WireGuard; NetBird and Headscale are not in Debian 13 |
| restic and its systemd timers | must read root-owned data and restore a host without containers | Debian |
| Monitoring agent | must report when the container platform is down | Debian |
| Podman and its helpers | runs the containers | Debian |
| `unattended-upgrades` | patches everything above | Debian |

### Containerised services

| Service | Note |
|---|---|
| Caddy (reverse proxy) | the only container reachable from the internet (#4) |
| Keycloak, Nextcloud, Euro-Office | one stack each |
| PostgreSQL, Redis and similar | inside the stack that uses them, never shared and never native |
| VPN control plane, if #15 needs one | an ordinary web service |
| Monitoring servers (Uptime Kuma, Healthchecks) | on a different host from the ones they watch, or they fail together |
| All later applications (phases 3–5) | same rule |

### Upgrade strategy

| | Native | Containers |
|---|---|---|
| Security fixes | daily, `unattended-upgrades`. Samba and most C packages get fixes from the security archive; Podman and restic (Go) mostly wait for a Debian point release | daily, within a pinned minor tag, through the update job below; Caddy is pinned exactly (#4) |
| Major versions | with the Debian release, tested on a restored copy first; run `samba-tool ntacl sysvolreset` after a major Samba upgrade or rollback (#9) | a reviewed change of the image tag in Ansible, one stack at a time, after a backup |
| Rollback | one package within the same Debian release: `apt` downgrade (tested for Samba in #9). A Debian release upgrade: VM snapshot taken just before it with the host shut down, or a full restore; never an `apt` downgrade | manual upgrade: set the old tag. Automatic update: use the local `:previous` tag. **Both only if the data format is unchanged**; otherwise also restore the backup taken before the update |
| Restarts | kernel updates need a planned reboot window | only the affected stack restarts |

**Automatic image updates.** Podman's own `podman-auto-update.timer` is not enough for services with data. The tag stays the same when its content changes, so there is no old tag to go back to. Its service also prunes unnamed images afterwards, nothing takes a backup first, and its default automatic rollback could start an old image on data that the new one has already migrated. Freehold therefore disables that timer, which changes the rule from #4, and runs one update job per host:

1. Back up every stack. If a stack's backup fails, nothing is updated and #7 raises an alert.
2. Tag the image each auto-updating **container** runs as `localhost/rollback/<container>:running`. Tags are per container, so an application, its database and its cache do not overwrite each other's.
3. Run `podman auto-update --rollback=false`.
4. For every container whose image changed, or that is gone, move the `:running` image to `localhost/rollback/<container>:previous`. This also happens when the update failed. A container whose image did not change keeps its older `:previous`. Then remove the `:running` tag.
5. Run each stack's health check. A failure raises an alert, and a person decides between rolling back the image only and restoring the data too.
6. If everything succeeded, run `podman image prune -f`. It removes only images without a name, so this is where images older than `:previous` go.

`:previous` is therefore kept until that container's next real update, however many daily runs pass, and it needs no registry. If the job is interrupted, the leftover `:running` tag tells the next run to do step 4 first.

To roll back, Ansible sets the container's image to `:previous` without `AutoUpdate`. That also stops further updates of it, and the job leaves its tags alone, until someone has fixed the cause. Recording the image digest instead was tried first and failed: an image can have several digests, and the recorded one was not the one the registry served.

A stack may only use `AutoUpdate=registry` if its definition declares a backup and a health check. Otherwise its image is updated by hand. The lab tested the job for one container: a failed backup, a daily run without news, a daily run while rolled back, an interrupted job and a broken image (Evidence, block 3). #3 builds the job, #6 supplies the backup step, and #23 must test it with Nextcloud, which migrates its database at startup and refuses to start on data from a newer version.

> **Note, 2026-12-23 (#3):** the update job was built differently in three details. The rules above still apply: back up first, a failed backup stops every update, keep the previous image, check health afterwards, and let a person decide on rollback. [Build #3](../builds/003-ansible-base.md) has the reasons and the tests.
>
> - **No `podman auto-update` and no `AutoUpdate=registry`.** The command cannot leave out one stack, and unhealthy stacks must be skipped. The job pulls and restarts per container instead. Whether a stack is updated automatically is set by `auto_update` in its definition, with the same condition: a declared backup and a health check. Without the label, CVE-2026-121885 (below) no longer has a way in through auto-update.
> - **Each container runs from its own local name,** `localhost/freehold/<container>:current`. With the published name, updating one stack would also change what other stacks on the same image start next.
> - **No `:running` tag.** It protected the old image while a pull moved the name the container ran from. A pull no longer does that. `localhost/rollback/<container>:previous` works as described.

**Manual upgrades.** Changing the tag and going back worked for a PostgreSQL minor version with the data intact (Evidence, block 3). A PostgreSQL **major** version cannot be rolled back that way, or upgraded by changing the tag. It needs a dump and a load. The same caution applies to applications that migrate their database at startup, such as Nextcloud and Keycloak.

### Backup strategy

The host's restic, running as root from systemd timers, backs up both kinds. No backup tool runs inside a container.

| | Native | Containers |
|---|---|---|
| What | state directories, for example `/var/lib/samba` and `/etc/samba` | database dumps, plus the volumes holding files |
| How it is consistent | the DC uses `samba-tool domain backup`, or a copy taken with Samba stopped (#8 picks one) | dump with the database's own tool, streamed to restic; files are copied with the application in maintenance mode or stopped. Dump and files are taken in the same window, so they match |
| Must be preserved | xattrs and ACLs, or Group Policy breaks silently (#9) | numeric owners, because files belong to subordinate UIDs. The new host must use the same ID range (below) |
| Not backed up | packages (reinstalled by Ansible) | images and quadlet files (recreated by Ansible) |
| Restore order | Ansible base, then state, then re-run the DC playbook | Ansible stack, then volume, or an empty database plus the dump |

**The service account's IDs are fixed.** `useradd` hands out subordinate ID ranges in the order accounts are created, so `freehold` can get a different range on a new host. Restored volumes are then unreadable to their own containers (Evidence, block 3). Ansible must therefore set the UID and GID of `freehold`, and its ranges in `/etc/subuid` and `/etc/subgid`, to the same explicit values on every host, before Podman is first used. #3 implements this, and #6 must test a restore on a freshly built host.

Never copy a running database's files. #6 implements this and #8 times a full DC restore.

### Accepting Debian's slow container runtime patches

On 2026-12-23 Debian 13's Podman had six open CVEs that are fixed in testing (plus one marked unimportant), and crun had five open, four of them fixed in testing (Evidence, block 6). We accept this, with these conditions:

1. **Rootless only.** No rootful containers on any host. This keeps the damage within the `freehold` account. CVE-2026-94603, which weakens a container's restrictions, does not affect rootless containers.
2. **Only reviewed images.** Most of these CVEs need a malicious image. Images come from a list in the repo with full registry names, and customers cannot run their own.
3. **No secrets in the environment of the service account.** CVE-2026-57231 lets an image read variables from the Podman process. Secrets go through `podman secret`, as in the lab.
4. **No `podman load` or `podman kube play` of files from outside the project** (CVE-2025-11395, CVE-2025-9566).
5. **Someone watches.** #7 alerts on new open CVEs for Podman, crun, netavark and aardvark-dns, and each is assessed against this list.
6. **A writable volume is shared only between containers of the same stack**, and tmpfs mounts in such a stack use `notmpcopyup` (see CVE-2026-133553 below). This includes the tmpfs mounts that `ReadOnly=true` adds by itself: set `ReadOnlyTmpfs=false` and list them explicitly. Containers in systemd mode and `--image-volume=tmpfs` can add such mounts too, so #3 checks the generated OCI configuration for `tmpcopyup` rather than only the quadlet file.

The five crun CVEs:

| CVE | Assessment for Freehold |
|---|---|
| CVE-2026-133553 | **Applies, and has no fix in any Debian release yet.** See below |
| CVE-2026-88264, CVE-2026-88265 | not exposed: they need a container without its own `/dev` mount, and Podman mounts one |
| CVE-2026-47766 | not exposed, for the same reason |
| CVE-2026-30892 | not exposed through Podman: `podman exec --user 1` ran as uid 1 when the reviewer tested it in this lab. Only calling `crun exec -u 1` directly is affected, and nothing in Freehold does |

**CVE-2026-133553** needs no malicious image. A compromised container that shares a writable volume with a container being created can make crun copy image files onto host files. A stack where an application and its background worker share a volume, as Nextcloud's usually do, fits that description. Rootless operation limits the files to those the `freehold` account can write, but that includes the other stacks' data and quadlet files. The flaw is in tmpfs mounts with `tmpcopyup`, which Podman adds by default, so condition 6 removes the trigger until there is a fix.

The remaining risk is that an image we trust can be compromised at its source. CVE-2026-121885 would then let it restart other services of the `freehold` account through auto-update, and any escape reaches every stack on the host, because they share one account.

## Rationale

- **The rule matches what is technically possible.** Samba, WireGuard and restic only work with host privileges. Putting them in privileged containers would hide that, not reduce it.
- **It puts isolation where the attacks arrive.** Web applications have the largest attack surface and the most frequent updates, and rootless containers suit both.
- **Recovery does not depend on what failed.** With VPN, restic and the agent native, a host with a broken Podman can still be reached, seen and restored.
- **Debian is chosen for the DC.** A compromised or unpatched DC costs the customer the whole domain, while a runtime flaw is limited by rootless operation. Debian delivers Samba fixes through its security archive without a subscription. AlmaLinux has the better runtime but cannot run the DC from its own packages.
- **A rule outlasts a list.** New services in phases 3–5 can be placed without a new decision.

## Long-term consequences

- **Upgrades:** one Debian major upgrade roughly every two years moves Samba, Podman and restic together, so it needs a full rehearsal on a restored copy. Applications upgrade independently of it.
- **Backup/restore:** one tool and one schedule for both kinds, but each new stack must declare its dump command and volumes. A stack without that declaration must not be deployable (#3, #6).
- **Security:** native services run as root, so the list must stay short. Restic can read everything on the host, so its credentials must not be able to delete old backups (#6). The DC and the web applications still share a kernel when they share a host. Only separate VMs change that, and #31 should weigh it heavily.
- **Customer isolation:** unaffected inside a host, because one host serves one customer. Containers are not a boundary between customers.
- **Monitoring:** two sources of health, system units and the `freehold` account's user units. #7 must cover both.
- **Operating cost:** no image building for native components. The recurring work is the CVE review above, and translating upstream Compose files to quadlets (#4).
- **Handover:** Debian packages plus systemd units, both documented upstream. One rule explains where anything runs.
- **Lock-in:** low. Images run on any OCI runtime, native state is in the components' own formats, and restic is open source.
- **For the admin interface (#53, #54):** each service definition in #3 needs a field for its kind, native or container, because status, upgrade and rollback differ. Native components should be shown but not switched off from the interface.
- **What becomes harder:** using new Podman features before Debian 14, and any service that wants a privileged container. Such a service needs a new decision, not an exception.

## Evidence

Code and full output: [`lab/005-base-vs-containers/`](../../lab/005-base-vs-containers/). `run.sh` rebuilds the lab and runs all 71 checks, and all of them passed. "expected: fail" marks checks where failing is the correct result.

The host was a Debian 13 systemd container, not a VM, with rootless Podman nested in it. The DC was provisioned but not running during its backup; #9 tested a running one.

**1. VPN and backup need the host** ([placement.txt](../../lab/005-base-vs-containers/evidence/placement.txt))

```text
PASS native: create wg interface (expected: ok)
    ip: RTNETLINK answers: Operation not permitted
PASS rootless container, host network, NET_ADMIN: create wg interface (expected: fail)
PASS native restic as root (expected: ok)
    error: openfile for readdirnames failed: open /data: permission denied
PASS rootless restic container with the directory mounted (expected: fail)
```

**2. Native restic keeps the DC's ACLs** ([native-backup.txt](../../lab/005-base-vs-containers/evidence/native-backup.txt))

```text
SYSVOL files with security.NTACL before: 12
PASS restic restore (expected: ok)
SYSVOL files with security.NTACL after: 12
PASS NTACLs, POSIX ACLs and owners identical (expected: ok)
PASS sysvolcheck after restore (expected: ok)
PASS dbcheck after restore (expected: ok)
```

**3. Upgrade, rollback, backup and restore of a containerised database** ([container-backup.txt](../../lab/005-base-vs-containers/evidence/container-backup.txt))

```text
PASS upgrade = change the image tag, restart the unit (expected: ok)
17.6
PASS roll back = old tag, restart (expected: ok)
17.5
PASS data after rollback (expected: ok)
owner inside the volume, seen from the host: 100069:100069
PASS owner restored (expected: ok)
PASS data after volume restore (expected: ok)
PASS load the dump into the newer version (expected: ok)
PASS data after dump restore (expected: ok)
```

The same volume read with another subordinate ID range:

```text
/etc/subuid:freehold:100000:65536
/etc/subuid:other:165536:65536
PASS readable with the original range (expected: ok)
    cat: /srv/moved-volume/PG_VERSION: Permission denied
PASS readable with another range (expected: fail)
```

The update job's order and rollback ([auto-update.txt](../../lab/005-base-vs-containers/evidence/auto-update.txt)):

```text
PASS backup fails (no repository), so no update (expected: fail)
PASS still the old version (expected: ok)
PASS backup works, so the update runs (expected: ok)
PASS new version runs (expected: ok)
# from here only the job's own tags keep the old image
    au.service updated=false
PASS next daily run, nothing new (expected: ok)
PASS roll back to :previous, without a registry (expected: ok)
PASS old version runs again (expected: ok)
PASS data after update and rollback (expected: ok)
PASS daily run while rolled back (expected: ok)
PASS still the old version (expected: ok)
# a job that is interrupted right after the update (here the tag moves from 17.6 to 17.5)
PASS next daily run finishes the bookkeeping (expected: ok)
PASS 17.6 runs again (expected: ok)
# an update to an image that does not work
PASS the job reports the broken update (expected: fail)
PASS roll back to :previous (expected: ok)
PASS data survived the broken update (expected: ok)
```

**4. A native agent survives a failure of the container platform** ([runtime-failure.txt](../../lab/005-base-vs-containers/evidence/runtime-failure.txt))

```text
# stop the service account's systemd user manager and its containers
PASS native agent answers with the container account down (expected: ok)
PASS container agent answers with the container account down (expected: fail)
```

**5. Packages per distribution** ([distributions.txt](../../lab/005-base-vs-containers/evidence/distributions.txt), from `distributions.sh`): `samba-dc` is "NOT PACKAGED" on AlmaLinux 10, including EPEL.

**6. Open runtime CVEs in Debian 13** ([runtime-cves.txt](../../lab/005-base-vs-containers/evidence/runtime-cves.txt)), from Debian's tracker for [podman](https://security-tracker.debian.org/tracker/source-package/podman) and [crun](https://security-tracker.debian.org/tracker/source-package/crun). The descriptions used above are on the tracker's page for each CVE, for example [CVE-2026-94603](https://security-tracker.debian.org/tracker/CVE-2026-94603).

Podman 5.4.2's tmpfs defaults, read from the OCI configuration (`podman init`, then the file in `podman inspect --format '{{.OCIConfigPath}}'`) in the same lab with `KEEP=1`:

```text
--tmpfs /x              /x    rw rprivate nosuid nodev tmpcopyup
--tmpfs /x:notmpcopyup  /x    rw rprivate nosuid nodev
--read-only             /tmp, /run and /var/tmp   rw rprivate nosuid nodev tmpcopyup
```

Other sources:

- [Debian 13 release notes, 5.2.3.2](https://www.debian.org/releases/trixie/release-notes/issues.en.html): limited security support for Go and Rust packages. Restic is also written in Go, so the same limit applies to it. It had no open issues in the [tracker](https://security-tracker.debian.org/tracker/source-package/restic) on the same date.
- [Ubuntu: CVE-2026-57231](https://ubuntu.com/security/CVE-2026-57231) and [Ubuntu Pro coverage](https://ubuntu.com/security/esm)
- [Fedora release life cycle](https://docs.fedoraproject.org/en-US/releases/lifecycle/)
- [PostgreSQL: upgrading a cluster](https://www.postgresql.org/docs/current/upgrading.html): minor versions keep the storage format, major versions do not

## Acceptance criteria

- [x] Decision record in docs/decisions/ listing native components vs containerised services — evidence: this file, tables "Native components" and "Containerised services"; placement tested in Evidence blocks 1 and 4, and in spike #9 for Samba
- [x] Upgrade and backup strategy described for both kinds — evidence: sections "Upgrade strategy" and "Backup strategy"; tested in Evidence blocks 2 and 3 (including automatic update, rollback and ID ranges), and in spike #9 for Samba upgrades and rollback

## Revisit when

- Debian 14 is released: re-run both labs and move, which also brings a newer Podman.
- A runtime CVE allows escape from a **rootless** container with a trusted image, and Debian has no fix within a week. Then take Podman from another source or move the containers to a separate VM with a faster-patched OS.
- #31 decides on separate VMs for the DC and the applications. The application VM then no longer needs a Samba package, so the base OS choice for it is open again.
- #15 picks a VPN client that is not in Debian: its package source and update routine must be added here.
- A service cannot run rootless.
