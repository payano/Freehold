# One Samba domain controller per customer: setup, backup and a restore in four minutes

Issue: #8

## Question

Each customer gets one domain controller (DC), so there is no second one to take over. Is that acceptable if the DC can be rebuilt quickly?

1. Can Ansible create the domain with nothing done by hand?
2. Should DNS come from Samba's internal server or from BIND with Samba's module (BIND9_DLZ)?
3. Which backup do we rely on: `samba-tool domain backup`, a copy of Samba's files, or a snapshot of the VM?
4. How long does it take to go from a lost machine to a working DC? The limit is 30 minutes.
5. What can users still do while the DC is down?

## Context

- [Spike #9](009-samba-ad-dc-native-vs-container.md) decided that Samba runs natively from Debian's packages. It left to this spike: the choice of backup method, a timed restore that includes the TLS certificate, a certificate that does not depend on Samba's automatic one, the administrator password on the command line, and raising the functional level.
- [Decision #5](../decisions/005-base-image-vs-containers.md) and [build #3](../builds/003-ansible-base.md) define the base every host gets. The DC is a role in it, `ansible/roles/samba_ad`, so what was tested here is the code customers will run.
- #6 stores backups off-site and #7 delivers alerts. This spike gives them something to call: `freehold-dc backup` and `freehold-dc health`.
- The Proxmox lab (#2) and Windows clients (#10) do not exist yet. The tests use KVM virtual machines and a Linux client.

## Alternatives considered

### DNS: Samba's internal server (recommended)

- Pro: nothing to install or configure. One process fewer to patch and monitor, 3 MB of memory instead of about 70 MB.
- Pro: Samba's own advice is to start with it, and that the back end can be changed at any time ([Samba wiki](https://wiki.samba.org/index.php/The_Samba_AD_DNS_Back_Ends)). Switching to BIND and back worked in the lab (Evidence, block 2).
- Con: it only forwards other names. No cache, no DNSSEC validation, and it answers `NOERROR` without an address where the right answer is `NXDOMAIN` (Evidence, block 2). This does not matter if clients ask the router or the VPN's resolver, which is recommended below for another reason too.

### DNS: BIND9_DLZ

- Pro: a complete DNS server: cache, DNSSEC validation, correct `NXDOMAIN`, zone transfers, conditional forwarding.
- Con: a second service that the domain depends on. When only `named` stopped, all 23 protocol checks failed, although Samba was running (Evidence, block 2).
- Con: `named` loads a Samba library and opens Samba's database, so upgrades of either package can break the other. BIND 9.20 loads a module that is named after 9.18.
- Con: a service with a long history of security updates, on the machine that holds every password hash.

### Backup: Samba's files, copied while it is stopped (recommended, first copy)

`tar` of `/var/lib/samba` and `/etc/samba` with extended attributes and ACLs.

- Pro: the restored DC is the same DC: name, address, SID, certificate, DNS records. Nothing changes for clients.
- Pro: plain files. Anyone can open them, and a single file can be fetched.
- Con: Samba stops for about a second (Evidence, block 4).
- Con: only correct when the domain has **one** DC. With several, the others have seen newer changes and would ignore the restored one's (USN rollback). Samba's wiki warns against restoring a single DC in a domain that still works, for that reason. The tool counts the DCs and refuses.

### Backup: `samba-tool domain backup offline` (recommended, second copy)

- Pro: Samba's supported format, made while the DC runs. The only one that is right for a domain with several DCs, and the way to build a test copy of a domain.
- Con: can only be restored under a **new** DC name ([Samba wiki](https://wiki.samba.org/index.php/Back_up_and_Restoring_a_Samba_AD_DC)). In spike #9 that broke signed time and the certificate, and monitoring and services such as Keycloak must be pointed at the new name.

### Backup: a snapshot of the whole VM

- Pro: the fastest way back: about 15 seconds, including the operating system (Evidence, block 5). Consistent even while users are being created, when the guest agent freezes the file systems.
- Con: depends on the virtualisation platform being there. It lies on the same system as the VM unless copied, and about 1.7 GB instead of 0.15 GB per copy.
- Con: brings back everything, including a broken operating system or an intruder.
- Use it before upgrades and as an extra copy, not as the only backup.

### A second DC instead of a fast restore

- Pro: no interruption when one machine fails.
- Con: twice the servers to run and patch for every customer, plus replication to monitor. It protects against a broken machine, but not against deletions or bad changes, which replicate within seconds. Backup and restore are needed anyway.
- Not tested. The role does not prevent it, and #12 decides where DCs run.

## Setup

Everything is in [`lab/008-samba-single-dc/`](../../lab/008-samba-single-dc/). `run.sh` builds the lab from nothing, runs every test and writes the evidence. It takes about 19 minutes and needs Docker and `/dev/kvm`.

| VM | Address | Role |
|---|---|---|
| dc1 | 10.80.0.11 | DC for `ad.alfa.lab.test`, with 1000 users, 50 groups and 40 MB in SYSVOL. Outage and restore |
| dcb | 10.80.0.12 | DC for `ad.beta.lab.test`. DNS comparison, VM snapshot, functional level, refusals |
| client | 10.80.0.20 | Debian computer joined to dc1's domain with adcli and SSSD |

- Debian 13.8 (cloud image), 2 vCPU and 1.5 GB memory each. Samba 4.22.11, BIND 9.20.30, SSSD 2.10.1.
- A dnsmasq on 10.80.0.1 stands for the office router: it forwards each AD domain to its DC and everything else to the internet.
- "All protocol checks" are the 23 checks from lab 009, run from the client: DNS, Kerberos, LDAP, LDAPS with a verified certificate, Global Catalog, SMB, RPC, joining a computer, dynamic DNS, creating policies and users, changing a password, signed time.
- The VM snapshot uses the same steps as Proxmox VE's snapshot mode: freeze through the QEMU guest agent, start a QEMU backup job, thaw ([Proxmox documentation](https://pve.proxmox.com/pve-docs/chapter-vzdump.html)).

What the role adds to spike #9's playbook:

- **No domain by accident.** On a host without a domain it stops, unless told to create or to restore one.
- **The administrator password** is encrypted with SOPS and reaches Samba on standard input, never on a command line.
- **A private CA per domain**, kept with the domain. The server certificate is renewed automatically when 60 days are left.
- **Firewall:** the AD ports are only open to the customer's networks. The base got source networks, port ranges and secrets for native components for this.
- **RPC ports 61000–61099** instead of 49152–65535. The range is outside the kernel's range for outgoing connections, and blocks far fewer ports for other services than spike #9's setting did.
- **`freehold-dc`:** backup, restore, health check, certificate.

## Findings

1. **Ansible creates the domain with no manual steps.** `site.yml` took 169 s from an empty Debian VM to a working DC, and a second run changed nothing. All 23 protocol checks passed. On a host without a domain, and without a choice between creating and restoring, the playbook stops and says what to do (block 1).
2. **Both DNS servers do what a domain needs.** Lookups, SRV records, signed dynamic updates and all protocol checks work with both, and both refuse unsigned updates and zone transfers. The internal server lacks DNSSEC validation and correct answers for internet names that do not exist. Both are fast: a median of 0.30 ms and 0.63 ms for a domain name. For a name with a bad DNSSEC signature the internal server timed out in this run and answered `NOERROR` in an earlier one; BIND answered `SERVFAIL` both times. The internal server has no cache; repeated internet names were quick because the router caches them (block 2).
3. **BIND adds a way to lose the domain.** When only `named` stopped, every protocol check failed. The back end can be changed in both directions on a live DC, so choosing the internal server now closes no door (block 2).
4. **One command makes both backup copies.** Samba was away for 0.9 s. The whole command took 35 s, nearly all of it a database check and `samba-tool`'s compression while the DC was running (block 4).
5. **A lost DC was back in 3 min 16 s, and checked from a client 8 s later.** That is from starting an empty VM: 15 s to boot, the rest for the playbook, which installs the whole base and then the backup. SID, users, groups, policies, SYSVOL content, permissions and CA were identical to before (block 4).
   - A user created after the backup was gone, as expected.
   - A computer that had changed its machine password after the backup was **no longer trusted**. Its users could still log in with cached passwords, and joining again repaired it.
6. **A snapshot of the running VM is a valid backup.** It was taken while users were being created. File systems were frozen for 0.13 s. After going back, the DC answered within 15 s with a clean database (block 5). In the first seconds the time server had not yet synchronised (stratum 0).
7. **When the DC is down, users who have logged in before can keep working** (block 3, Linux client with SSSD):

   | Works | Does not work |
   |---|---|
   | Login for anyone who has logged in on that computer before. It took 12 s the first time and 6 s after that, because the client waits for the DC | Login for anyone new on that computer |
   | Services the user already has a ticket for, until the ticket expires (10 hours by default) | New Kerberos tickets, so single sign-on to other services |
   | Group membership that is already known | Password changes, joining computers, new policies |
   | The internet, **if** clients ask the router for names | The internet, if clients use the DC as their DNS server |
   | AD names the router has cached (up to 15 minutes) | Other AD names |

   After a power cut the DC answered everything 15 s after it was switched on. The client took another 126 s before a user new to it could log in, because SSSD waits between its attempts to reach a DC. In earlier runs it was between 1 s and 91 s.
8. **The tool refuses what would do damage:** a changed or incomplete backup, another host's backup, a backup from a domain with two DCs, and creating or restoring over an existing domain. A creation that was killed halfway is not taken for a domain, and the next run completes it (block 6).
9. **Problems are noticed.** With Samba stopped, the hourly check fails and writes alerts to the journal. Samba comes back by itself after a crash. A certificate with 20 days left was reported and then renewed from the same CA (block 6).
10. **A backup of a domain with an error in its database can be restored.** The backup finishes with its own exit code (4) and says so, the restore finishes with a warning, and one command repairs the error. Afterwards all protocol checks passed (block 8).
11. **A playbook run that fails is safe and says why.** A damaged backup and a refused administrator password both stop with the reason shown, and no copy of the backup, which holds every password hash, stays on the host. Opening AD to the internet is refused before the host is contacted, so the firewall never changes (block 8).
12. **The functional level can be raised to 2016** after setting `ad dc functional level` and running `functionalprep`. Without the setting, Samba refuses. All checks passed afterwards (block 7).

Mistakes found on the way, now fixed and covered by the tests:

- Provisioning writes the host's old resolver into `smb.conf` as DNS forwarder, after the role's own setting, so the DC forwarded to a server that was switched off.
- The first backup recorded 0 DCs because of a wrong query, and the restore refused it. The backup now fails at once if it cannot count the DCs.
- The first refusal tests passed because the tool crashed, not because it refused. They now require the right message.
- The independent review found four more. A backup with database errors could be made but not restored. `client_networks: 0.0.0.0/0` opened the firewall before the role refused it. A failed restore left the backup on the host. The reason for a failed domain creation was hidden.

## Evidence

All blocks are from one run of `run.sh` on an empty lab: 76 checks passed, none failed. Some lines are left out or shortened; the complete output is in the linked files. "expected: fail" means that the command had to fail for the check to pass.

**1. Creating the domain** ([01-deploy-dc1.txt](../../lab/008-samba-single-dc/evidence/01-deploy-dc1.txt), [06-deploy-dcb.txt](../../lab/008-samba-single-dc/evidence/06-deploy-dcb.txt), [03-protocols.txt](../../lab/008-samba-single-dc/evidence/03-protocols.txt))

```text
dc1                        : ok=62   changed=38   unreachable=0    failed=0    skipped=2    rescued=0    ignored=0
  site.yml alfa -e samba_ad_new_domain=true: 169 s
dc1                        : ok=58   changed=0    unreachable=0    failed=0    skipped=3    rescued=0    ignored=0
  site.yml alfa: 68 s

(dcb, without saying what to do on a host that has no domain)
Task failed: Action failed: dcb has no domain. For a new customer: -e samba_ad_new_domain=true. To restore a lost domain controller: -e samba_ad_restore_from=BACKUP_DIRECTORY

  ok    LDAPS (636)                        u:ALFA\Administrator
  ok    RPC endpoint mapper (135)          61001=drsuapi 61001=lsarpc 61002=samr 61002=netlogon
  ok    Create a GPO (writes SYSVOL)       GPO 'lab-5640' created as {814B77D9-EFFF-4E46-9C02-9322CF55E556}
  ok    Signed NTP (udp 123, MS-SNTP)      68-byte reply, signature verified, stratum 2
== ad.alfa.lab.test: 0 failed
```

**2. DNS** ([07-dns.txt](../../lab/008-samba-single-dc/evidence/07-dns.txt); the two columns are printed one after the other in the file)

```text
                                              internal                            BIND9_DLZ
a domain name                                 NOERROR                             NOERROR
SRV record of the domain                      NOERROR                             NOERROR
a name that does not exist, in the domain     NXDOMAIN                            NXDOMAIN
a name that does not exist, on the internet   NOERROR                             NXDOMAIN
the same, asked directly at the forwarder     NXDOMAIN                            NXDOMAIN
a large answer over TCP                       status: NOERROR, 4 records          status: NOERROR, 5 records
a bad DNSSEC signature (dnssec-failed.org)    timed out                           SERVFAIL
lookup of a domain name, 1000 times           median 0.30 ms, slowest 1.6 ms      median 0.63 ms, slowest 1.2 ms
the same internet name, 200 times             median 0.21 ms, slowest 1.0 ms      median 1.67 ms, slowest 2.4 ms
unsigned dynamic update                       update failed: REFUSED              update failed: REFUSED
signed dynamic update (Kerberos)              10.80.0.99                          10.80.0.99
zone transfer to anyone                       Transfer failed                     Transfer failed
DNS away while Samba restarts                 0.9 s                               0.8 s
memory of the DNS server                      3 MB                                65 MB
listening on port 53                          dns[master]                         named

PASS all protocol checks with BIND (expected: ok)
PASS freehold-dc backup with BIND (expected: ok)
PASS protocol checks when only named has stopped (expected: fail)
PASS all protocol checks after switching back (expected: ok)
```

**3. The domain controller is down** ([04-outage.txt](../../lab/008-samba-single-dc/evidence/04-outage.txt))

```text
# the domain controller is down: power off
PASS anna logs in with the cached password (expected: ok)
    took 12.3 s
PASS and again, now that SSSD knows it is offline (expected: ok)
    took 6.3 s
PASS a wrong password is still refused (expected: fail)
PASS bo, who never logged in here, cannot log in (expected: fail)
PASS anna's groups are known (expected: ok)
PASS a service ticket she already has still works (expected: ok)
PASS no new Kerberos ticket (expected: fail)
PASS no password change (expected: fail)
PASS internet names, DNS through the router (expected: ok)
PASS AD names the router has asked for lately (it caches them for 15 minutes) (expected: ok)
PASS other AD names (expected: fail)
PASS internet names, when clients use the domain controller as their DNS server (expected: fail)
# the domain controller is back
    from power on until it answers everything: 15.3 s
PASS bo, who never logged in here, can log in (expected: ok)
    after another 125.5 s
```

**4. Backup and full restore** ([05-restore.txt](../../lab/008-samba-single-dc/evidence/05-restore.txt))

```text
# backup
    objectSid: S-1-5-21-1639536211-275267883-94685336 users=1006 groups=88 gpos=3 sysvol=a97fe846bdf3e7f8 ca=6A:24:17:32:8A:3C:B1:
PASS freehold-dc backup (expected: ok)
    took 35.1 s
    Samba was away for 0.9 s
host=dc1 realm=AD.ALFA.LAB.TEST dcs=1 samba=Version 4.22.11-Debian-4.22.11+dfsg-0+deb13u3 date=2026-12-23T19:06:59Z
    261 SHA256SUMS
    54 dbcheck.txt
    106598400 files.tar
    116 info
    47061220 samba-backup-2026-12-23T19-06-38.186941.tar.bz2
# changes after the backup, which a restore cannot bring back
    Sucessfully validated join to domain ad.alfa.lab.test
PASS the client is trusted (expected: ok)
machine password version 2
PASS the client changes its machine password, as Windows does every 30 days (expected: ok)
machine password version 3
User 'late' added successfully
# disaster: the VM and its disk are gone
        15 s  empty Debian VM answers on SSH
    dc1                        : ok=62   changed=37   unreachable=0    failed=0    skipped=3    rescued=0    ignored=0
PASS site.yml with the backup (expected: ok)
       196 s  playbook finished, the DC's own health check passes
    ok
PASS SYSVOL permissions are intact (expected: ok)
      ok    Password change (kpasswd 464)      Password changed.
      ok    Signed NTP (udp 123, MS-SNTP)      68-byte reply, signature verified, stratum 2
    == ad.alfa.lab.test: 0 failed
PASS all protocol checks from the client (expected: ok)
    took 8.1 s
# the same domain?
    objectSid: S-1-5-21-1639536211-275267883-94685336 users=1006 groups=88 gpos=3 sysvol=a97fe846bdf3e7f8 ca=6A:24:17:32:8A:3C:B1:
PASS same objectSid (expected: ok)
PASS same users (expected: ok)
PASS same groups (expected: ok)
PASS same gpos (expected: ok)
PASS same sysvol (expected: ok)
PASS same ca (expected: ok)
    ERROR: Failed to get password for user 'late': Unable to find user "late"
PASS the user made after the backup is gone (expected: fail)
    Checked 4852 objects (0 errors)
PASS dbcheck (expected: ok)
    Password for anna@AD.ALFA.LAB.TEST:
    Warning: Your password will expire in 41 days on Wed Feb  3 19:01:59 2027
PASS a user logs in, checked by the DC (expected: ok)
# the computer that changed its password after the backup
    kinit: Preauthentication failed while getting initial credentials
PASS it is no longer trusted (expected: fail)
    Password: pamtester: successfully authenticated
PASS its users still log in with cached passwords (expected: ok)
    Sucessfully validated join to domain ad.alfa.lab.test
PASS joining it again repairs it (expected: ok)
PASS a user who never logged in here can log in, so the client is online again (expected: ok)
```

**5. VM snapshot while users are created** ([08-vm-snapshot.txt](../../lab/008-samba-single-dc/evidence/08-vm-snapshot.txt))

```text
users written so far: 62
    file systems frozen: 1, for 0.13 s
    backup finished after 5 s
PASS snapshot backup while users are written (expected: ok)
    1.7 GB
PASS the DC answers again (expected: ok)
    14.6 s after the restore began
    64
PASS users in the restored database (expected: ok)
    Checked 3865 objects (0 errors)
PASS dbcheck (expected: ok)
PASS all protocol checks (expected: ok)
```

**6. Refusals, health check and an interrupted creation** ([10-guards.txt](../../lab/008-samba-single-dc/evidence/10-guards.txt))

```text
# restore refuses
    dcs=1
PASS the backup knows it is the only domain controller (expected: ok)
    freehold-dc: the backup is damaged or incomplete
PASS refused: a damaged backup
    freehold-dc: the backup is from 'dc9', but this host is called 'dcb'; give it that name first
PASS refused: another host's backup
    freehold-dc: this host already holds a domain
PASS refused: a good backup over a live domain
    freehold-dc: this host already holds a domain
PASS refused: a new domain over a live one
    healthy
PASS the live domain is untouched (expected: ok)
# health and the hourly check
    samba-ad-dc.service is not running;DNS does not answer for ad.beta.lab.test;DNS does not forward other names;Kerberos gives no ticket;LDAPS certificate is missing, wr
PASS refused: health, with Samba stopped
    See "systemctl status freehold-dc-check.service" and "journalctl -xeu freehold-dc-check.service" for details.
PASS the hourly check fails (expected: fail)
    Dec 23 19:06:10 dcb freehold-dc[1446]: ALERT samba-ad: LDAPS certificate is missing, wrong or expires within 30 days
PASS and leaves alerts in the journal (expected: ok)
    healthy again
PASS a crash is repaired by systemd (expected: ok)
    LDAPS certificate is missing, wrong or expires within 30 days
PASS refused: health, with a certificate that has 20 days left
    samba-ad: ok
PASS the hourly check renews it, from the same CA (expected: ok)
# creating a domain is cut off
    freehold-dc: the domain has 2 domain controllers; join a new one instead of restoring files
PASS refused: a backup of a domain with two domain controllers, on an empty host
PASS killed after 4 seconds (expected: fail)
PASS the half-made domain does not count (expected: fail)
PASS the next run completes it (expected: ok)
    12/23/26 19:08:07  12/24/26 05:08:07  krbtgt/AD.BETA.LAB.TEST@AD.BETA.LAB.TEST
PASS with the right password for Administrator (expected: ok)
```

**7. Functional level** ([09-functional-level.txt](../../lab/008-samba-single-dc/evidence/09-functional-level.txt))

```text
before:
  Domain: (Windows) 2008 R2
  Lowest: (Windows) 2008 R2
ERROR: Domain function level can't be higher than the lowest function level of a DC!
schema: objectVersion: 88
Skip Domain Update 88: 434bb40d-dbc9-4fe7-81d4-d57229f7b080
Skip Domain Update 89: a0c238ba-9e30-4ee6-80a6-43f731e9a5cd
Forest function level changed!
All changes applied successfully!
after:
  Domain: (Windows) 2016
  Lowest: (Windows) 2016
Checked 3870 objects (0 errors)
== ad.beta.lab.test: 0 failed
```

**8. Runs that fail, and a backup with database errors** ([11-failures.txt](../../lab/008-samba-single-dc/evidence/11-failures.txt))

```text
# AD open to the internet
    setting 'client_networks': 0.0.0.0/0 is too much of the internet
PASS refused: client_networks 0.0.0.0/0
    2
PASS the firewall is unchanged (expected: ok)
# a backup of a database with an error
Modified 1 records successfully
    healthy
PASS the DC works, nothing shows the error (expected: ok)
    freehold-dc: the backup is complete and can be restored, but dbcheck finds errors in the live database: /root/flawed/dbcheck.txt
PASS refused: a clean result, because dbcheck finds the error
# an empty host again
    freehold-dc: the backup is damaged or incomplete
PASS refused: a damaged backup, through the playbook
    ls: cannot access '/var/lib/freehold/dc-restore': No such file or directory
PASS no copy of the backup is left on the host (expected: fail)
    freehold-dc: Samba refused Administrator's password: ERROR: Failed to set password for user 'Administrator': (19, '0000052D: Constraint violation - check_password_restrictions: the passw
PASS refused: a weak password, and the reason is shown
# restore the backup that has an error in it
    [DEPRECATION WARNING]: Importing 'to_native' from 'ansible.module_utils._text' is deprecated. This feature will be removed from ansible-core version 2.24. Use ansible.module_utils.common
            "WARNING: dbcheck finds errors that were already in the backup. Look with 'samba-tool dbcheck --cross-ncs', repair with '--fix --yes'"
    dcb                        : ok=63   changed=11   unreachable=0    failed=0    skipped=2    rescued=0    ignored=0
PASS the restore finishes (expected: ok)
    1
PASS and warns about the error (expected: ok)
    ls: cannot access '/var/lib/freehold/dc-restore': No such file or directory
PASS no copy of the backup is left on the host (expected: fail)
    Checked 3786 objects (0 errors)
PASS the command in the manual repairs it (expected: ok)
    == ad.beta.lab.test: 0 failed
PASS all protocol checks (expected: ok)
```

## Recommendation

**Run one DC per customer from the `samba_ad` role, with Samba's internal DNS, a daily `freehold-dc backup` stored off-site, and a VM snapshot before upgrades.** A lost DC is then an interruption of minutes, not a lost domain.

- **DNS:** the internal server. The domain's own DNS needs are met, and BIND adds a second service that can take the domain down. What BIND does better (cache, DNSSEC, correct negative answers) belongs in the resolver that clients use, not on the DC.
- **Clients ask the router or the VPN's resolver, which forwards only the AD domain to the DC.** This is the most useful step against outages: with the DC as their DNS server, clients lose the internet as soon as it is down. #12, #15 and #16 must plan for this.
- **Backup:** both copies in one command. The file copy gives the fast restore with an unchanged identity. Samba's own format is the way out if the files cannot be used or the domain gets more DCs.
- **Restore** as described in [`ansible/README.md`](../../ansible/README.md#domain-controller), and rehearse it: run `lab/008-samba-single-dc/run.sh` before each Samba or Debian upgrade.

For other tasks:

- **#6:** run `freehold-dc backup` at least daily, encrypt before upload, and keep daily copies for at least two weeks, so that a mistake found late can be undone. The time between backups decides how many computers must rejoin and how many password changes are lost, so several times a day is reasonable: it costs one second each.
- **#7:** alert on a failed `freehold-dc-check.service`, and check the DC from another machine too, because a DC that is off cannot report itself.
- **#10:** confirm on Windows what was tested here on Linux: cached login, and a computer that changed its password after the backup.
- **#22:** trust the domain's CA. It survives a restore.

## Long-term consequences

- **Upgrades:** unchanged from spike #9: security updates install themselves, a major version comes with the Debian release and needs `samba-tool ntacl sysvolreset`. A backup should be restored to the same Samba version it was made with, so keep the old Debian release installable until new backups exist. `freehold-dc backup` records the version, and the restore warns if it differs (the warning itself was not tested: the lab has one version).
- **Functional level:** domains are created at Samba's default, 2008 R2. Raising to 2016 worked with no failed checks, but it cannot be undone and rules out going back to a Samba version without it. Raise it only when a feature needs it. The commands are in `tests/functional-level.sh`.
- **Backup and restore:** each backup is about 0.15 GB for 1000 users, mostly SYSVOL. It contains every password hash, the Kerberos keys and the CA's key: whoever reads it owns the domain. Encryption before it leaves the host is a requirement on #6.
- **What a restore cannot bring back:** changes since the last backup. That includes the passwords that Windows computers change by themselves every 30 days ([Microsoft](https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/security/threat-protection/security-policy-settings/domain-member-maximum-machine-account-password-age)). With daily backups, about one in thirty computers would have to join again.
- **Security:** AD and its DNS are never open to the internet, and a setting that would do it is refused before any host is contacted: private and VPN ranges are allowed, public ones only up to the size one organisation can own (/16, or /32 for IPv6). The CA's key is on the DC. That adds no new risk, because whoever controls the DC controls the domain, and the CA can only issue names in that domain (name constraint).
- **Customer isolation:** one domain, one CA and one encrypted secrets file per customer. Nothing is shared.
- **Monitoring:** the hourly check covers the service, DNS, forwarding, Kerberos, SYSVOL, the certificate and the disk. It also alerts when the internet connection is down, because forwarding then fails.
- **Operating cost:** no manual work in normal operation. The restore should be rehearsed at least once a year per customer type, by someone who did not write it.
- **Handover:** the domain is standard Samba. Our own code is one shell script of about 150 lines, which only calls Samba's, OpenSSL's and Debian's tools. Both backup formats can be restored without it.
- **What this makes harder later:** adding a second DC means the file copy can no longer be used, and the restore becomes Samba's own procedure with a new name. The tool enforces this, but the manual must be rewritten then.
- **Lock-in:** none added. Samba can take part in a Windows AD, and the data can be moved by joining another DC.
- **In three years:** one Debian upgrade, and some restores of single customers. The CA is valid for 20 years. The largest risk is a restore that nobody has rehearsed, not Samba.

## Acceptance criteria

- [x] Domain provisioned with Ansible — evidence: Evidence block 1: `site.yml` on empty Debian VMs, the second run reports `changed=0`, all protocol checks pass
- [x] DNS choice made and documented: Samba internal DNS vs BIND9_DLZ — evidence: Alternatives, Findings 2 and 3, Evidence block 2: the same DC measured with both; internal DNS chosen
- [x] Backup with samba-tool domain backup and VM/volume snapshot — evidence: Findings 4 and 6, Evidence blocks 4 and 5: `freehold-dc backup` includes `samba-tool domain backup offline`; VM snapshot taken during writes and restored
- [x] Full restore of the DC in under 30 minutes, tested — evidence: Finding 5, Evidence block 4: from an empty VM to a verified DC, with a stopwatch
- [x] Documented what still works when the DC is down (cached logins) and what does not — evidence: Finding 7 with table, Evidence block 3

## Open questions

- **Windows clients** were not tested. Microsoft documents that Windows caches logins ([cached logon information](https://learn.microsoft.com/en-us/troubleshoot/windows-server/user-profiles-and-logon/cached-domain-logon-information)); #10 must confirm it, and see how a Windows computer behaves whose password is newer than the backup.
- **Restore time in production** also includes noticing the failure, getting a new server and fetching the backup from off-site storage. #6 should time the whole chain.
- **Real Proxmox snapshots** should be tried once #2 exists. The mechanism is the same, but the lab used QEMU directly.
- **Administrator's password expires** after 42 days with Samba's default policy, like all others. #14 sets the password policy.
