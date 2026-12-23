# Lab for spike #8: one Samba domain controller, backup and restore

Code and evidence behind [docs/spikes/008-samba-single-dc.md](../../docs/spikes/008-samba-single-dc.md). It tests the real role, [`ansible/roles/samba_ad`](../../ansible/roles/samba_ad/).
Three Debian 13 VMs (QEMU/KVM) run inside one Docker container, so the workstation needs only Docker, `/dev/kvm` and about 5 GB of free memory.

```sh
./run.sh /tmp/spike8        # everything from an empty lab, about 19 minutes; without an argument it replaces evidence/
KEEP=1 ./run.sh /tmp/spike8 # the same, and keep the VMs

./lab.sh up                 # just the VMs
./lab.sh play site.yml --limit customer_alfa -e samba_ad_new_domain=true
./lab.sh sh bash /repo/lab/008-samba-single-dc/tests/restore.sh    # any test on its own; outage and restore need join.sh first
./lab.sh ssh dc1            # a command, or a shell without a terminal
./lab.sh down               # remove the container and its volume
```

| Test | What it does |
|---|---|
| `join.sh` | joins the client to dc1's domain with adcli and SSSD |
| `outage.sh` | powers dc1 off and tries logins, tickets and names on the client |
| `restore.sh` | backs dc1 up, throws the VM away, rebuilds it from an empty Debian and the backup, with a stopwatch |
| `dns-compare.sh` | the internal DNS server, BIND9_DLZ on the same DC, and back |
| `snapshot.sh` | backs up dcb's disk while users are being created, and goes back to it |
| `functional-level.sh` | raises the domain to the 2016 level |
| `guards.sh` | what the tool refuses, what the health check notices, a creation that is cut off. Rebuilds dcb |
| `failures.sh` | playbook runs that fail (AD open to the internet, a damaged backup, a weak password), and restoring a backup with database errors. Rebuilds dcb |

Passwords are random per lab and stay in the lab's Docker volume, which `down` removes.
