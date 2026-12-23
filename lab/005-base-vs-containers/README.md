# Lab for decision #5: base image vs containers

Code and evidence behind [docs/decisions/005-base-image-vs-containers.md](../../docs/decisions/005-base-image-vs-containers.md).
The workstation needs Docker and a kernel with WireGuard. The host is the Debian 13 stand-in from [spike #4's lab](../004-container-platform/), with rootless Podman nested in it.

```sh
./run.sh [OUTDIR]            # build the host, run every test, remove the lab (about two minutes once images are cached)
KEEP=1 ./run.sh              # the same, but keep the lab container freehold-lab-005 to look around in
./distributions.sh [OUTDIR]  # package versions per distribution and Debian's open runtime CVEs, as of today
```

| Test | Shows |
|---|---|
| `tests/placement.sh` | WireGuard and root-owned backups work natively, not from a rootless container |
| `tests/native-backup.sh` | restic backs up and restores a provisioned DC with SYSVOL ACLs intact |
| `tests/container-backup.sh` | upgrade, rollback, dump and volume backup and restore of a containerised database, and why the subordinate ID range must be fixed |
| `tests/auto-update.sh` | an automatic image update runs only after a backup and can be rolled back, also after later runs, an interrupted job or a broken image |
| `tests/runtime-failure.sh` | a native agent still reports when the container account is down |

Each check prints `PASS` when the result matches the expectation, including checks that are expected to fail. `evidence/` holds the output quoted in the decision.
Passwords are random per run. The DC is provisioned but not started; [spike #9](../009-samba-ad-dc/) covers a running DC.
