# Lab for spike #9: Samba AD DC native vs in a container

Code and evidence behind [docs/spikes/009-samba-ad-dc-native-vs-container.md](../../docs/spikes/009-samba-ad-dc-native-vs-container.md).
Three Debian 13 VMs (QEMU/KVM) run inside one Docker container, so the workstation needs only Docker and `/dev/kvm`.

| VM | Address | Role |
|---|---|---|
| dc-native | 10.78.0.11 | Samba AD DC from Debian packages, realm `native.lab.test` |
| dc-ct | 10.78.0.12 (macvlan DC: .13) | the same packages in a rootful Podman quadlet, realm `ct.lab.test` |
| client | 10.78.0.20 | runs the tests |

```sh
./run-spike.sh /tmp/spike9          # everything from an empty lab (about an hour); output files land in /tmp/spike9
./run-spike.sh /tmp/spike9 upgrade  # only a fresh lab and the upgrade test (file 11, about 25 min)
./lab.sh up | down [--purge]        # just the VMs (--purge also drops the cached Debian image)
./lab.sh play client.yml
./lab.sh play dc-native.yml   [-e samba_suite=main|security|backports]
./lab.sh play dc-container.yml [-e net=host|macvlan|bridge] [-e samba_suite=...]
./check.sh native|host|macvlan|bridge     # 24 protocol checks from the client
./during.sh 10.78.0.11 30 ./lab.sh ssh dc-native systemctl restart samba-ad-dc   # outage seen by the client
./upgrade.sh                               # security update, major upgrade, rollback, on both DCs
./lab.sh ssh dc-ct bash -s -- localhost/samba-dc:main < tests/cap-matrix.sh   # privileges a containerised DC needs
./lab.sh ssh dc-native bash -s -- native cold < tests/backup-restore.sh       # DESTROYS and restores the DC
```

`evidence/` holds the output quoted in the write-up: files 01–13 from one `run-spike.sh` run, then file 11 again from `run-spike.sh evidence upgrade`.
The lab administrator password is random per lab and stays in the runner's Docker volume.
