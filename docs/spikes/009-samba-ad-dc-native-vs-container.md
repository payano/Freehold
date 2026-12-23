# Samba AD DC: native in the base image, not in a container

Issue: #9

## Question

Can the Samba AD domain controller run reliably in a container, or should it run natively on the base image? Concretely:

1. Does a containerised DC serve everything a domain member needs: DNS on port 53, Kerberos, LDAP, SMB/SYSVOL and the dynamic RPC range? Does that depend on the network mode (host network, macvlan, bridge with published ports)?
2. Does the volume under SYSVOL keep the extended attributes and ACLs Samba writes? What privileges does the container need for that?
3. How do backup, restore and upgrade compare between the two?

The answer feeds the decision on what goes in the base image (#5). It also decides whether the DC can follow the container layout from #4, and how backup (#6) and the single-DC spike (#8) treat it.

## Context

- One DC per customer, on a host that may also run that customer's containerised services (rootless Podman quadlets under a `freehold` service account, from #4). Whether that host sits at the customer or is hosted is #12.
- The DC is the security-critical core. CLAUDE.md asks for proven components there and custom code only as glue. A container is only worth having if it adds isolation or makes operations simpler.
- Windows and Linux clients join the domain (#10, #11). They need every protocol below, and they find the DC through the address the DC registers in its own DNS.
- The base OS is not decided yet (#5). Debian 13 "trixie" was used as the likely candidate, as in #4. Samba comes from Debian in both variants, so the comparison is about the packaging and not about the Samba build.
- The Proxmox lab (#2) does not exist yet, so the lab runs real VMs (QEMU/KVM) inside one Docker container on a workstation (see Setup).

## Alternatives considered

### Native: Debian packages on the host (recommended)

`samba-ad-dc` from Debian, provisioned by Ansible, run by Debian's `samba-ad-dc.service`.

- Pro: passed all 24 protocol checks (Evidence, block 1).
- Pro: the way Samba documents and supports a DC ([Samba wiki: Setting up Samba as an Active Directory Domain Controller](https://wiki.samba.org/index.php/Setting_up_Samba_as_an_Active_Directory_Domain_Controller)). Security updates arrive through Debian's security archive and `unattended-upgrades`, which applied one in the lab with a 2.5 s outage (Evidence, block 5).
- Pro: backup and restore are plain file operations on `/var/lib/samba` and `/etc/samba`, or `samba-tool domain backup` (Evidence, block 6).
- Pro: the host reaches the DC on its own address, and its rootless containers reach it through the host gateway (Evidence, block 4).
- Con: Debian's unit has no `Restart=`, so a crashed DC stays down. A drop-in (`Restart=on-failure`) fixes that; it is in `dc-native.yml` (Evidence, block 5).
- Con: needs systemd-resolved masked, because it holds port 53 on loopback on stock Debian. Containerised variants need the same.

### Container: rootful Podman quadlet, host network

The same Debian packages in an image, run by a rootful quadlet with `Network=host`, state on host directories.

- Pro: passed all 24 protocol checks, like native (Evidence, block 1).
- Pro: the image pins one Samba version, and a rollback is "start the old image", which worked (Evidence, block 5). Native rollback with `apt-get install --allow-downgrades` worked just as well.
- Con: it only works as host root, without a user namespace, and with `CAP_SYS_ADMIN` (Evidence, block 2). SYSVOL's ACLs live in the `security.NTACL` xattr, which needs `CAP_SYS_ADMIN` in the initial user namespace. With the host's network namespace too, the container keeps the mount, user and PID namespaces plus AppArmor and seccomp, but an escape is root with `CAP_SYS_ADMIN` on the host. Native Samba also runs as root, so the container adds little isolation.
- Con: every Samba security update means rebuilding the image and replacing the container. Nothing does that by itself, unlike `unattended-upgrades` for the native package. `podman auto-update` from #4 only follows registry images.
- Con: Samba's tools (`samba-tool`, `ldbsearch`, `dbcheck`) must run inside the container, and offline tools need a second container with the same mounts (`tests/backup-restore.sh`). That is more to document and hand over.
- Con: signed NTP for Windows clients needs the host's chrony to reach the DC's `ntp_signd` socket in a bind-mounted directory, with the group set by Ansible.

### Container: macvlan

The container gets its own address on the LAN.

- Pro: the DC has an address of its own, independent of the host.
- Con: the host and every container on it cannot reach the DC. That is how macvlan works: traffic between a macvlan interface and its parent is not switched (Evidence, block 4). The services from #4 (Keycloak, Nextcloud) need LDAP on that DC, so this breaks the platform unless more networking is added (a macvlan shim interface on the host).
- Con: signed NTP fails, because the host's chrony does not listen on the DC's address (23/24 checks, Evidence, block 1).

### Container: bridge network with published ports

- Con: unusable. Samba registers the address it sees on its own interface, the container's 10.89.0.2, in AD DNS. Clients are then sent there, and Kerberos, LDAP, SMB and join fail (20 of 24 checks failed, Evidence, block 1).
- Con: the dynamic RPC range cannot be published as a whole. A first attempt with 100 ports failed to start, because port 49176 was in use on the host: the range overlaps the kernel's ephemeral ports (32768–60999) (Evidence, blocks 1 and 8). The lab then gave Samba and the published ports a 10-port range of their own.

### Rootless container

- Con: does not work. Provisioning crashes with the default subordinate ID range and fails with "Access Denied" with 5 million IDs. Storing the NTACL in `user.NTACL` lets it provision, but `samba-tool ntacl sysvolcheck` then fails, because the tools read `security.NTACL` (Evidence, block 2). A DC whose own consistency check fails is not an option.

### Upstream image `quay.io/samba.org/samba-ad-server` (considered, not lab-tested)

- The samba-in-kubernetes project publishes an AD DC image. Its README runs it with `--privileged` and says: "Because the Samba AD DC uses certain file system xattrs this container must currently be run with privileges" ([samba-container README](https://github.com/samba-in-kubernetes/samba-container)). That is the same limit the lab found, with more privileges than the lab's `CAP_SYS_ADMIN`. It would also add a third-party release cadence on top of Debian's. Not tested, because it cannot change the privilege result.

### A dedicated VM for the DC (out of scope here)

Real isolation between the DC and the services would come from a separate VM, not a container. Whether each customer gets one or more VMs is #5 and #31. Inside whatever VM runs the DC, this spike's result applies: install it natively.

## Setup

All code is in [`lab/009-samba-ad-dc/`](../../lab/009-samba-ad-dc/). `run-spike.sh OUTDIR` rebuilds everything below from an empty lab and writes the evidence files 01–13 in [`lab/009-samba-ad-dc/evidence/`](../../lab/009-samba-ad-dc/evidence/).

- Workstation: Arch Linux with Docker and `/dev/kvm`. The runner container (`runner/Containerfile`, Debian 13) holds QEMU, Ansible core and a bridge with NAT and a DNS forwarder (dnsmasq, 10.78.0.1).
- Three VMs from the Debian 13 generic cloud image: kernel 6.12.122, ext4, 2 vCPU, 1.5 GiB RAM each.

| VM | Address | Role |
|---|---|---|
| dc-native | 10.78.0.11 | Samba from Debian packages, realm `native.lab.test` |
| dc-ct | 10.78.0.12 (macvlan DC: .13) | the same packages in a rootful Podman 5.4.2 quadlet, realm `ct.lab.test` |
| client | 10.78.0.20 | runs the tests |

- Samba 4.22.11 (Debian 13: `deb13u1` in the point release, `deb13u3` in trixie-security) and 4.25.4 (trixie-backports). An apt pin on `src:samba` selects the version (`container/apt/`), so both variants start on the same `deb13u1`.
- `ansible/dc-native.yml`: masks systemd-resolved, installs and provisions Samba (internal DNS, forwarder 10.78.0.1), masks `smbd`/`nmbd`/`winbind`, adds the `Restart=on-failure` drop-in and the `SocketBindDeny=` drop-in for user slices, and lets chrony sign time through `ntp_signd`.
- `ansible/dc-container.yml -e net=host|macvlan|bridge`: builds `container/Containerfile` on the VM, stores the admin password as a Podman secret, and runs the quadlet `templates/samba-dc.container.j2` (`AddCapability=CAP_SYS_ADMIN`, `NoNewPrivileges=true`, `Restart=always`). State lives in `/srv/samba-dc-<net>/`. The host's chrony serves signed time.
- Tests:
  - `tests/check-dc.sh` (run by `check.sh`) runs 24 checks from the client against one DC: DNS SRV over UDP and TCP, the DC's own A record, forwarding, Kerberos AS over UDP and TGS over TCP, LDAP with Kerberos sealing, refusal of a plain bind, LDAPS, Global Catalog 3268/3269 (LDAPS and GC TLS verified against the CA Samba generated, `private/tls/ca.pem`, with the normal hostname check), the CLDAP locator, SYSVOL over SMB with Kerberos and its ACL, the endpoint mapper and the dynamic port each RPC interface lands on (`tests/epm.py`), DRSUAPI, joining a computer, the machine account, a secure dynamic DNS update, creating a GPO (writes SYSVOL), creating a user, kpasswd, and MS-SNTP signed time verified with the machine account's key (`tests/ntp_signed.py`).
  - `tests/cap-matrix.sh` provisions a throwaway domain in a container per privilege setting and runs `sysvolcheck` and samba.
  - `tests/coexist.sh` checks whether the host and a rootless container on a bridge network (the #4 platform) reach the DC. `tests/gc-ports.sh` checks whether the service account can bind the DC's unprivileged ports while samba is stopped.
  - `during.sh` runs `tests/probe.py` on the client, which asks for the LDAP rootDSE and connects to 88 and 445 every 0.1 s, while a command runs on a DC, and reports each outage.
  - `upgrade.sh`: security update, major upgrade and rollback on both DCs. After each step: `sysvolcheck` on the state the step left, `sysvolreset` and `sysvolcheck` again, the 24 checks from the client on the reset ACLs, `sysvolcheck` after the client's GPO, `sysvolcheck` after a GPO created by the DC's own tools, then `sysvolreset` and `dbcheck`.
  - `tests/backup-restore.sh native|container cold|noxattr|samba-tool` backs a DC up, wipes its state and restores it.

## Findings

1. **Host network and native serve every protocol; macvlan and bridge do not.** Native and the host-network container passed all 24 checks, including signed NTP and dynamic RPC on ports 49153/49154. Macvlan passed 23: no signed NTP. Bridge failed 20, because the DC registers its container address in AD DNS (Evidence, block 1).
2. **A containerised DC needs host root without a user namespace, plus `CAP_SYS_ADMIN`.** With Podman's default capabilities provisioning fails with Access Denied. With `CAP_SYS_ADMIN` (also with `no-new-privileges`) or `--privileged`, provisioning, `sysvolcheck` and samba work. Every user-namespaced form fails: rootful with a 5M-ID user namespace, and rootless with the default or a 5M subordinate range, with `--privileged`, or with xattrs in a tdb file. `user.NTACL` provisions but fails `sysvolcheck` (Evidence, block 2).
3. **SYSVOL's ACLs survive on ext4 only if the xattrs are kept.** Samba stores the NT ACL in `security.NTACL` next to POSIX ACLs (Evidence, block 2). A cold backup with `tar --xattrs --xattrs-include='*' --acls` restored a DC that passed `sysvolcheck`. The same tar without xattrs restored a DC that starts and has a clean `dbcheck`, but `sysvolcheck` fails: the NTACLs are gone. Nothing warns about that until Group Policy breaks (Evidence, block 6). #6 must store xattrs.
4. **Neither variant is reachable from rootless containers on the host's own address, both are through the host gateway.** A rootless container on a bridge network (#4) cannot reach the DC at the host's IP, but reaches it as `host.containers.internal`, or under the DC's name with `--add-host <fqdn>:host-gateway`. With macvlan nothing on the host reaches the DC (Evidence, block 4). Services from #4 that need LDAP must use the host-gateway mapping.
5. **The Global Catalog and dynamic RPC ports can be protected from the service account.** #4 left this open. With samba stopped, the unprivileged `freehold` account can bind 3268, 3269 and 49153. A systemd drop-in for all user slices with `SocketBindDeny=tcp:3268-3269` and `SocketBindDeny=tcp:49152-65535` blocks that, including rootless Podman publishing port 3268, while port 8080 and outgoing connections still work (Evidence, block 3). It covers every login user's processes, not system services; it is in `dc-native.yml`.
6. **Outages are about the same for both: about 2 s for a restart, about 14 s for a host reboot, and a few seconds for a crash.** A crash (`kill -9` of the main process) is restarted by the drop-in on native (3.5 s, including the drop-in's 2 s `RestartSec`) and by `Restart=always` on the container (2.3 s) (Evidence, block 5).
7. **Security updates: about 3 s on both, automatic only on native.** `unattended-upgrades` with Debian's default origins installed `deb13u3` on the native DC. The container needed its image rebuilt and the container replaced by Ansible. Both passed every check, `sysvolcheck` and `dbcheck` afterwards (Evidence, block 5).
8. **The major upgrade 4.22 → 4.25 and the rollback work on both, with one SYSVOL step and one client caveat.** Both upgraded with a 3–6 s outage and a clean `dbcheck`, and both went back to 4.22 on the state 4.25 had written, with all 24 checks passing (Evidence, block 5). Two things are the same on both variants:
   - 4.22 writes an object ACE `(OA;OICI;;edacfd8f-…;;AU)` (Apply Group Policy) into each policy's filesystem ACL; 4.25 does not. Each version's `sysvolcheck` therefore reports the other's ACLs as wrong. `samba-tool ntacl sysvolreset` fixes it in both directions, so it must run after every major upgrade or rollback.
   - A 4.22 `samba-tool gpo create` from the client against a 4.25 DC fails with Access Denied, also after `sysvolreset`, while the same client creates GPOs on a 4.22 DC, including one rolled back from 4.25. The client's version is the likely cause. The test does not fully isolate it, because the client authenticates with Kerberos while the DC-side GPO create uses a password. Upgrading the admin tools with the DC avoids the problem either way.
   The first attempt to upgrade failed because the pin only moved `src:samba` to backports, while 4.25 also needs newer libraries from there (`libngtcp2-16`). `-t trixie-backports` (Debian's documented way to use backports) fixed it on both (Evidence, block 8).
9. **Backup and restore behave the same on both.** Cold tar with xattrs: about 0.1 s to write, restored in place in about 1–2 s. `samba-tool domain backup offline` with the DC running: about 5 s, restored in 8–9 s, but only under a new DC name, because the old one "already exists" (Evidence, block 6). The container needs a second container with the same mounts for offline tools. A restore under a new name leaves two things broken on both variants, and both are now confirmed:
   - **Signed NTP:** the restore recreates `ntp_signd` as `root:root`, so chrony cannot use the signing socket. Re-running the playbook changes exactly the task that sets `root:_chrony`, and signed NTP works again.
   - **TLS:** the auto-generated certificate still names the old DC (`CN=DC-NATIVE…`), while DNS sends clients to the new name. With certificate verification, LDAPS and GC TLS fail with a hostname mismatch, and re-running the playbook does not help. Deleting `private/tls/*.pem` and restarting makes Samba generate a new certificate, and all 24 checks pass. That also generates a new CA, which every LDAPS client must then trust again.
10. **Creating a GPO makes `sysvolcheck` complain, until `sysvolreset`.** After every step of the upgrade test, on 4.22 and 4.25, native and container alike, `sysvolcheck` failed both after the client created a GPO and after the DC's own tools did (Evidence, block 5). That is why `upgrade.sh` and `tests/backup-restore.sh` reset SYSVOL before their first `sysvolcheck`. It is a Samba behaviour, not a container one, but monitoring that runs `sysvolcheck` must expect it.
11. **The playbooks are idempotent.** A second run of `client.yml`, `dc-native.yml` and `dc-container.yml` right after deployment reports `changed=0` on every host (Evidence, block 7). The container playbook decides whether the image changed by comparing image IDs before and after the build, so a partial rebuild also restarts the container.

## Evidence

Blocks 1–7 are from one run of `run-spike.sh` on an empty lab, except file `11`, which comes from `run-spike.sh OUTDIR upgrade` (a fresh lab plus `upgrade.sh`) after a quoting fix in `upgrade.sh`. All are quoted from [`lab/009-samba-ad-dc/evidence/`](../../lab/009-samba-ad-dc/evidence/). `...` marks a shortened line; lines in brackets are annotations, not output.

**Block 1: protocols per variant** (`03`–`06`; native and host network passed all 24, shown in full in `03` and `04`)

```text
== native.lab.test at 10.78.0.11
  ok    DNS SRV (udp 53)                   0 100 389 dc-native.native.lab.test.
  ok    Kerberos AS+TGS (tcp 88)           cifs/dc-native.native.lab.test@NATIVE.LAB.TEST: kvno = 1
  ok    LDAP (389, Kerberos sealed)        dn: CN=Administrator,CN=Users,DC=native,DC=lab,DC=test
  ok    LDAPS (636)                        u:NATIVE\Administrator
  ok    Global Catalog TLS (3269)          u:NATIVE\Administrator
  ok    SMB SYSVOL ACL                     GROUP:BUILTIN\Administrators
  ok    RPC endpoint mapper (135)          49153=drsuapi 49153=lsarpc 49154=samr 49154=netlogon
  ok    Join a computer                    Joined 'LABPC' to dns domain 'native.lab.test'
  ok    Create a GPO (writes SYSVOL)       GPO 'lab-14597' created as {24037128-4DD2-4A37-9E54-DC8859920830}
  ok    Signed NTP (udp 123, MS-SNTP)      68-byte reply, signature verified, stratum 4
== native.lab.test: 0 failed
== ct.lab.test: 0 failed                   (host network, 04)
== ct.lab.test at 10.78.0.13               (macvlan, 05)
  FAIL  Signed NTP (udp 123, MS-SNTP)      no reply (timed out)
== ct.lab.test: 1 failed
== the host's ephemeral port range: 32768	60999      (bridge, 06)
== ct.lab.test at 10.78.0.12
  FAIL  DNS: DC's address is reachable     10.89.0.2
  FAIL  Kerberos AS (udp 88)               kinit: Cannot contact any KDC for realm 'CT.LAB.TEST' while getting initial credentials
  FAIL  Join a computer                    Failed to join domain: failed to find DC for domain CT - A domain controller for this domain was not found.
== ct.lab.test: 20 failed
== what the DC registered for itself in AD DNS
10.89.0.2
```

**Block 2: privileges a containerised DC needs** (`07`)

```text
rootful, default capabilities                        PROVISION FAILED: ERROR(runtime): uncaught exception - (3221225506, '{Access Denied} ...')
rootful, + SYS_ADMIN                                 provision ok | sysvolcheck ok | samba stays up | 0 permission errors in log
rootful, + SYS_ADMIN, no-new-privileges              provision ok | sysvolcheck ok | samba stays up | 0 permission errors in log
rootful, --privileged                                provision ok | sysvolcheck ok | samba stays up | 0 permission errors in log
rootful, NTACL in user.* xattr (non-default)         provision ok | sysvolcheck FAILED: ... No data available ... | samba stays up
rootful, user namespace of 5M IDs, + SYS_ADMIN       PROVISION FAILED: ERROR(runtime): uncaught exception - (3221225506, '{Access Denied} ...')
rootless, default subuid range                       PROVISION FAILED: INTERNAL ERROR: Security context active token stack underflow!
rootless, --privileged                               PROVISION FAILED: INTERNAL ERROR: Security context active token stack underflow!
rootless, xattrs in a tdb file (posix:eadb)          PROVISION FAILED: INTERNAL ERROR: Security context active token stack underflow!
rootless, 5M subuids                                 PROVISION FAILED: ERROR(runtime): uncaught exception - (3221225506, '{Access Denied} ...')
rootless, 5M subuids, NTACL in user.* xattr          provision ok | sysvolcheck FAILED: ... No data available ... | samba stays up
== deployed container
privileged=false userns= network=host apparmor=containers-default-0.62.2 caps-added=[CAP_SYS_ADMIN]
== where SYSVOL keeps its ACLs
security.NTACL
system.posix
```

**Block 3: the DC's unprivileged ports and the service account** (`09`, samba stopped)

```text
default:         389 refused: Permission denied; 3268 bind allowed; 3269 bind allowed; 49153 bind allowed; 8080 bind allowed;
SocketBindDeny:  389 refused: Permission denied; 3268 refused: Operation not permitted; 3269 refused: Operation not permitted; 49153 refused: Operation not permitted; 8080 bind allowed;
rootless podman publishing 3268:  Error: rootlessport listen tcp 0.0.0.0:3268: bind: operation not permitted
outgoing connection from the service account: works
```

**Block 4: reaching the DC from the host and its rootless containers** (`08`, `05`)

```text
== native
host itself -> 10.78.0.11:                              53 ok  88 ok  389 ok  445 ok
rootless container (bridge) -> 10.78.0.11:              53 NO  88 NO  389 NO  445 NO
rootless container -> host.containers.internal:       53 ok  88 ok  389 ok  445 ok
same, with --add-host dc-native.native.lab.test:host-gateway: 53 ok  88 ok  389 ok  445 ok
== container, host network
host itself -> 10.78.0.12:                              53 ok  88 ok  389 ok  445 ok
rootless container (bridge) -> 10.78.0.12:              53 NO  88 NO  389 NO  445 NO
rootless container -> host.containers.internal:       53 ok  88 ok  389 ok  445 ok
== the host and its rootless containers next to a macvlan DC
host itself -> 10.78.0.13:                              53 NO  88 NO  389 NO  445 NO
rootless container -> host.containers.internal:       53 NO  88 NO  389 NO  445 NO
```

**Block 5: outages, upgrades and rollback** (`10`, `11`; native first, then container)

```text
== Debian's unit: no Restart= line
== restart
277 probes, 1 outage(s): 1.7 s
275 probes, 1 outage(s): 2.4 s
== kill -9 of the main process (native with the Restart=on-failure drop-in)
277 probes, 1 outage(s): 3.5 s
275 probes, 1 outage(s): 2.3 s
== host reboot
563 probes, 1 outage(s): 13.3 s
1039 probes, 1 outage(s): 13.9 s
```

```text
== before: start from clean SYSVOL ACLs (earlier checks created GPOs over the network)
sysvolcheck (native): ok
sysvolcheck (host): ok
== native: security update by unattended-upgrades (Debian's default origins)
918 probes, 1 outage(s): 2.5 s
2:4.22.11+dfsg-0+deb13u3
sysvolcheck after the step: ok
sysvolcheck after sysvolreset: ok
  client checks (client tools 4.22) on reset ACLs:
== native.lab.test: 0 failed
sysvolcheck after the client created a GPO: FAILED
  DC tools: GPO 'own-5445' created as {46FDA6D2-A539-474E-A884-AF9351B9CE27}
sysvolcheck after the DC tools created a GPO: FAILED
Checked 3796 objects (0 errors)
== container: rebuild the image with the security update, replace the container
915 probes, 1 outage(s): 2.7 s
(the same sysvolcheck, check and GPO results as native)
== native: major upgrade from backports
922 probes, 1 outage(s): 6.0 s
Version 4.25.4-Debian-4.25.4+dfsg-1~bpo13+1
sysvolcheck after the step: FAILED
  default policy ACL on disk: O:DAG:DAD:P(A;OICI;FA;;;DA)(A;OICI;FA;;;EA)(A;OICIIO;FA;;;CO)(A;OICI;FA;;;DA)(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;AU)(OA;OICI;;edacfd8f-ffb3-11d1-b41d-00a0c968f939;;AU)(A;OICI;0x1200a9;;;ED)
sysvolcheck after sysvolreset: ok
  default policy ACL after reset: O:DAG:DAD:P(A;OICI;FA;;;DA)(A;OICI;FA;;;EA)(A;OICIIO;FA;;;CO)(A;OICI;FA;;;DA)(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;AU)(A;OICI;0x1200a9;;;ED)
  client checks (client tools 4.22) on reset ACLs:
  FAIL  Create a GPO (writes SYSVOL)       ERROR(runtime): uncaught exception - (3221225506, '{Access Denied} ...')
== native.lab.test: 1 failed
sysvolcheck after the client created a GPO: FAILED
  DC tools: GPO 'own-7969' created as {E9BE359D-D8C0-488F-B880-3D9A38262280}
sysvolcheck after the DC tools created a GPO: FAILED
Checked 3804 objects (0 errors)
== container: major upgrade, new image
1097 probes, 1 outage(s): 2.7 s
(the same sysvolcheck, ACL, check and GPO results as native)
== container: roll back to the 4.22 image on the upgraded state
550 probes, 1 outage(s): 2.2 s
sysvolcheck after the step: FAILED
  default policy ACL on disk: O:DAG:DAD:P(A;OICI;FA;;;DA)(A;OICI;FA;;;EA)(A;OICIIO;FA;;;CO)(A;OICI;FA;;;DA)(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;AU)(A;OICI;0x1200a9;;;ED)
sysvolcheck after sysvolreset: ok
  default policy ACL after reset: O:DAG:DAD:P(A;OICI;FA;;;DA)(A;OICI;FA;;;EA)(A;OICIIO;FA;;;CO)(A;OICI;FA;;;DA)(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;AU)(OA;OICI;;edacfd8f-ffb3-11d1-b41d-00a0c968f939;;AU)(A;OICI;0x1200a9;;;ED)
  client checks (client tools 4.22) on reset ACLs:
== ct.lab.test: 0 failed
== native: roll back to 4.22 packages on the upgraded state
552 probes, 1 outage(s): 2.8 s
sysvolcheck after the step: FAILED
sysvolcheck after sysvolreset: ok
  client checks (client tools 4.22) on reset ACLs:
== native.lab.test: 0 failed
Checked 3812 objects (0 errors)
```

**Block 6: backup and restore** (`13`; the container gave the same results, shown for the methods that differ)

```text
== native, cold
  before: 1 marker user, 2 GPOs, sysvolcheck ok, dbcheck: Checked 3787 objects (0 errors)
  tar (cold)                                     0.1 s
  restore until LDAPS answers                    1.3 s
  after: 1 marker user, 2 GPOs, sysvolcheck ok, dbcheck: Checked 3787 objects (0 errors)
== native, noxattr
  after: 2 marker user, 2 GPOs, sysvolcheck FAILED (... Could not access /var/lib/samba/sysvol/native.lab.test: No data available ...), dbcheck: Checked 3788 objects (0 errors)
== native, samba-tool
  domain backup offline (DC running)             4.7 s
  restore as DC-NATIVE (the old name): FAILS: ERROR(ldb): uncaught exception - Entry CN=DC-NATIVE,OU=Domain Controllers,DC=native,DC=lab,DC=test already exists
  restore as DC-R31639 until LDAPS answers       8.4 s
  after: 3 marker user, 2 GPOs, sysvolcheck ok, dbcheck: Checked 3795 objects (0 errors)
== container, cold
  restore until LDAPS answers                    1.9 s
  after: 1 marker user, 2 GPOs, sysvolcheck ok, dbcheck: Checked 3787 objects (0 errors)
== container, noxattr
  after: 2 marker user, 2 GPOs, sysvolcheck FAILED (... Could not access /var/lib/samba/sysvol/ct.lab.test: No data available ...), dbcheck: Checked 3788 objects (0 errors)
== container, samba-tool
  domain backup offline (DC running)             4.5 s
  restore as DC-HOST (the old name): FAILS: ERROR(ldb): uncaught exception - Entry CN=DC-HOST,OU=Domain Controllers,DC=ct,DC=lab,DC=test already exists
  restore as DC-R4908 until LDAPS answers        9.2 s
  after: 3 marker user, 2 GPOs, sysvolcheck ok, dbcheck: Checked 3795 objects (0 errors)
== protocol checks right after the samba-tool restores
  FAIL  LDAPS (636)                        ldap_sasl_bind(SIMPLE): Can't contact LDAP server (-1)
  FAIL  Global Catalog TLS (3269)          ldap_sasl_bind(SIMPLE): Can't contact LDAP server (-1)
  FAIL  Signed NTP (udp 123, MS-SNTP)      no reply (timed out)
== native.lab.test: 3 failed
(the same three for ct.lab.test)
== signing socket directory and TLS certificate after the restores
  native:    root:root 750 /var/lib/samba/ntp_signd
  native:    DC DC-R31639, subject=O=Samba Administration, OU=Samba - temporary autogenerated HOST certificate, CN=DC-NATIVE.native.lab.test
  container: root:root 750 /srv/samba-dc-host/lib/ntp_signd
  container: DC DC-R4908, subject=O=Samba Administration, OU=Samba - temporary autogenerated HOST certificate, CN=DC-HOST.ct.lab.test
== re-running the playbooks (tasks that changed)
  changed: TASK [Let chrony use the signing socket]
dc-native                  : ok=16   changed=1    unreachable=0    failed=0    skipped=3    rescued=0    ignored=0
  changed: TASK [Install the quadlet]
  changed: TASK [Start the DC]
  changed: TASK [Let the host's chrony use the signing socket]
dc-ct                      : ok=13   changed=3    unreachable=0    failed=0    skipped=1    rescued=0    ignored=0
  native:    root:_chrony 750 /var/lib/samba/ntp_signd
  container: root:_chrony 750 /srv/samba-dc-host/lib/ntp_signd
  FAIL  LDAPS (636)                        ldap_sasl_bind(SIMPLE): Can't contact LDAP server (-1)
  FAIL  Global Catalog TLS (3269)          ldap_sasl_bind(SIMPLE): Can't contact LDAP server (-1)
== native.lab.test: 2 failed
(the same two for ct.lab.test)
== after letting Samba generate a new TLS certificate for the new DC name
== native.lab.test: 0 failed
== ct.lab.test: 0 failed
```

**Block 7: idempotency** (`01`, second run of every playbook right after deployment)

```text
== second run of every playbook (idempotency)
client                     : ok=5    changed=0    unreachable=0    failed=0    skipped=0    rescued=0    ignored=0
dc-native                  : ok=16   changed=0    unreachable=0    failed=0    skipped=3    rescued=0    ignored=0
dc-ct                      : ok=13   changed=0    unreachable=0    failed=0    skipped=1    rescued=0    ignored=0
```

**Block 8: two failures from earlier runs, fixed in the code since** (not in `evidence/`; the lab no longer reproduces them)

The bridge container publishing Samba's RPC ports 49152–49251 (journal on dc-ct), before the template got its own 10-port range:

```text
Dec 22 19:23:43 dc-ct samba-dc[6396]: Error: cannot listen on the TCP port: listen tcp4 :49176: bind: address already in use
Dec 22 19:23:44 dc-ct systemd[1]: Failed to start samba-dc.service - Samba AD DC in a container (bridge network).
```

The first major upgrade, with only the `src:samba` pin and no `-t trixie-backports` (`dc-native.yml -e samba_suite=backports`):

```text
E: Unable to correct problems, you have held broken packages.
   Unable to satisfy dependencies. Reached two conflicting decisions:
   1. samba-libs:amd64=2:4.25.4+dfsg-1~bpo13+1 Depends libngtcp2-16 (>= 1.12.0~)
      but none of the choices are installable:
      - libngtcp2-16:amd64=1.22.1-1~bpo13+1 is not selected for install
```

## Recommendation

**Install the Samba AD DC natively from the base OS's packages, managed by Ansible. Do not containerise it.** Use `lab/009-samba-ad-dc/ansible/dc-native.yml` as the starting point for the real role in #3 and #8.

Why this is the best long-term choice rather than the quickest:

- **The container adds no real isolation.** The only container that works runs as host root, without a user namespace, with `CAP_SYS_ADMIN` and the host's network (Findings 1, 2). An escape from it is root on the host, which is where native Samba runs anyway. Upstream's own image needs `--privileged` for the same reason.
- **It adds work that never ends.** Every Samba security update would need an image rebuild and a container replacement, which Debian's `unattended-upgrades` does for the native package by itself (Finding 7). Every admin tool and every offline operation runs through `podman exec` or a second container.
- **Clients see no difference.** Protocols, outages, upgrades and backups behaved the same (Findings 1, 6–9). The container's one advantage, rollback by image, was matched by an apt downgrade.
- **It is the supported, documented way.** Anyone who has run a Samba DC can take it over.

Concrete rules for #3, #6, #8 and later service tasks:

- Mask systemd-resolved on the DC host and point it at the DC itself. Mask `smbd`, `nmbd` and `winbind` (member-server daemons).
- Install the `Restart=on-failure` drop-in for `samba-ad-dc.service` and the `SocketBindDeny=` drop-in for `user-.slice` (Finding 5).
- Back up `/var/lib/samba` and `/etc/samba` with xattrs and ACLs, or with `samba-tool domain backup`, and test restores with `sysvolcheck`, not just a running DC (Findings 3, 9). Re-run the DC playbook after a restore: it puts back the `ntp_signd` group that signed NTP needs.
- After a major Samba upgrade or rollback, run `samba-tool ntacl sysvolreset`. Upgrade the admin tools with the DC (Finding 8).
- Services in rootless containers reach the DC through `host.containers.internal` or `--add-host <dc-fqdn>:host-gateway` (Finding 4).
- Do not rely on Samba's auto-generated TLS certificate. Issue the DC a certificate from a CA that Freehold manages, with the DC's name in the SAN, and deploy it with Ansible. Then a restore under a new name is a certificate change, not a new CA for every LDAPS client such as Keycloak (#22) (Finding 9).
- Never use macvlan or a bridge with published ports for the DC.

## Long-term consequences

- **Upgrades:** Samba follows the base OS release, with security fixes from the security archive applied automatically. Major versions come with the OS release or, deliberately, from backports with `-t`. Each major upgrade needs `sysvolreset`, and the admin tools should be upgraded with the DC, because a 4.22 client could not create a GPO on a 4.25 DC (Finding 8). `upgrade.sh` is a ready-made test for that path, including the rollback. A rollback must happen before the domain or forest functional level is raised, which this spike did not test.
- **Backup/restore (#6):** plain files, but xattrs are mandatory, and a backup without them restores a DC that looks healthy until Group Policy is used (Finding 3). `samba-tool domain backup offline` runs with the DC up, but its restore needs a new DC name. DNS names, clients' cached DC, monitoring and the TLS certificate change too: with Samba's auto-generated certificate, LDAPS breaks until a new one (and a new CA) is generated (Finding 9). #8 must pick one method and time a full restore, including the certificate.
- **Security:** Samba runs as root in both variants. The native DC shares the host with the rootless services from #4. Ports below 1024 are root-only by default and `SocketBindDeny=` covers 3268/3269 and the RPC range, so the service account cannot take over any DC port while samba is down. Real separation between the DC and internet-facing services needs a separate VM (#5, #31), not a container.
- **What the port drop-in makes harder:** `SocketBindDeny=tcp:49152-65535` on `user-.slice` refuses every TCP listener on those ports for every login user, including the `freehold` service account and all its rootless containers. Services that listen on high ports by default must be configured below 49152. Examples: TURN/WebRTC media relays for video meetings (#33), and passive FTP data ports (#39). It applies to TCP only and to user slices only: system services, rootful containers and root are not restricted. Outgoing connections are not affected (Evidence, block 3).
- **Lab shortcuts the real role must not copy:** the playbooks pass the administrator password to `samba-tool domain provision --adminpass`, where it is visible in the process list while provisioning runs. They also turn off SSH host-key checking (`host_key_checking = False`, `StrictHostKeyChecking=no`), which is acceptable only for throwaway VMs. #3 and #8 must handle both properly.
- **Customer isolation:** one DC per customer, unchanged by this choice.
- **Monitoring (#7):** watch `samba-ad-dc.service`, probe LDAP, Kerberos and SMB from outside, and run `dbcheck` regularly. `sysvolcheck` reports after every GPO created over the network, so a monitoring check must allow for that or run `sysvolreset` first (Finding 10).
- **Operating cost:** no image pipeline for the DC. One Ansible role, the base OS's update mechanism, and two systemd drop-ins.
- **Handover:** the standard Samba setup, documented upstream. The non-obvious parts (the two drop-ins, chrony's `ntp_signd` group, `sysvolreset` after upgrades, xattrs in backups) are in the playbook with comments and in this write-up.
- **Lock-in:** none added. Samba from distribution packages, AD-compatible data that Samba can back up and restore, and joining a second DC remains possible.
- **Cost in three years:** at least one OS major upgrade, which carries a Samba major upgrade with it, tested with `upgrade.sh`. Against that: no image pipeline, and no container privileges to justify in a security review.

## Acceptance criteria

- [x] Test native install and at least one container approach (host network or macvlan) — evidence: Setup; Findings 1, 2; Evidence blocks 1 and 2 (native, rootful container with host network, macvlan and bridge, all deployed by Ansible and tested from a client; 12 privilege settings for the container)
- [x] Verify DNS (port 53), Kerberos, LDAP, SMB and the dynamic RPC range — evidence: Finding 1; Evidence block 1 (24 checks per variant: DNS over UDP/TCP, Kerberos over UDP/TCP, LDAP/LDAPS/GC, CLDAP, SMB/SYSVOL, endpoint mapper with dynamic ports 49153/49154 and DRSUAPI, plus join, dynamic DNS, GPO, kpasswd and signed NTP)
- [x] Verify SYSVOL xattr/ACL support on the volume — evidence: Findings 2, 3; Evidence blocks 2 and 6 (`security.NTACL` on ext4, `sysvolcheck` per privilege setting, restore with and without xattrs)
- [x] Compare backup, restore and upgrade for both — evidence: Findings 7–9; Evidence blocks 5 and 6 (cold tar with and without xattrs and `samba-tool domain backup` on both; security update, major upgrade 4.22 → 4.25 and rollback on both, with outage times and checks)
- [x] Write-up in docs/spikes/ with a recommendation — evidence: this file, section Recommendation (native Debian packages managed by Ansible, with the drop-ins, backup and upgrade rules listed there)

## Open questions

- **Rollback after raising the functional level:** the rollback was tested at the provisioning default level. Raising the domain or forest level (for example to 2016, which 4.25 supports) is a one-way step that #8 should test before recommending it.
- **Second DC:** with one DC per customer, every outage above is an outage for the domain. Whether a second DC (at the customer or hosted) is worth it belongs with #12.
- **Base OS (#5):** results are from Debian 13. On another distribution the package names, the unit and the security-update mechanism differ, but Finding 2 is about the kernel and Samba and applies anywhere.
- **GPO ACLs:** why a GPO created over the network leaves an ACL that `sysvolcheck` reports is not known. Worth reporting upstream if it still happens on the newest Samba.
