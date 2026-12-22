# Handoff: spike #9, Samba AD DC native vs container

Paused 2026-12-22 at the owner's request. Delete this file before opening the PR: the write-up replaces it.

## State

- Branch `task/9-samba-ad-dc-native-in-base-vs-in-a-conta`, one work-in-progress commit, pushed. No PR, no criteria ticked on #9.
- Write-up drafted: `docs/spikes/009-samba-ad-dc-native-vs-container.md`. It passes `scripts/check_docs.py`. Recommendation: native.
- All lab code is done. shellcheck (as CI runs it) and yamllint (with CI's settings) pass on every file.
- The lab container `freehold-lab-009` is stopped.

## What is left

1. **Regenerate `evidence/` with one complete run:** `./run-spike.sh evidence` (about 55 min). The files in `evidence/` now come from more than one run: 01–11 from the last run (stopped during 11), 12–13 from the run before. In that earlier run the container backup and restore printed nothing, which has since been fixed (`remote()` now copies scripts to the VM).
2. Update the numbers in the write-up's Evidence blocks and Findings from the new files. Block 6 needs the container backup lines added (a manual test gave: cold restore 2.2 s, sysvolcheck ok). Block 5 changes slightly: `upgrade.sh` now resets SYSVOL first, so "sysvolcheck after upgrade" should read ok after the security update and FAILED only after the major version changes.
3. Delete this file, commit, push, `gh pr create` with `Closes #9`, tick the criteria on #9, `scripts/tasks.py move 9 Review`, run the `freehold-reviewer` agent, then arm auto-merge.

## Fixed this session

- Major upgrade: the apt pin only moved `src:samba`, but 4.25 also needs `libngtcp2-16` from backports. Fixed with `-t trixie-backports` (`default_release` in `dc-native.yml`, `-t` in the Containerfile). After that, upgrade and rollback work on both variants.
- `upgrade.sh` checks SYSVOL before resetting it and records the default policy's ACL. Finding: 4.22 writes an object ACE `(OA;OICI;;edacfd8f-…;;AU)` that 4.25 drops, so `sysvolreset` is needed after every major upgrade or rollback. A 4.22 client cannot create a GPO on a 4.25 DC (Access Denied).
- Bridge mode: publishing 49152–49251 collided with the host's ephemeral ports (49176 in use). Bridge now uses a 10-port RPC range (`RPC_PORTS`).
- `check-dc.sh`: timeouts on the signed-NTP setup commands (they hung against the bridge DC), and FAIL lines show the actual error.
- `gc-ports.sh`: stops the user slice so that "default" really is without the filter.
- `run-spike.sh`: keeps going after a failed check (`set +e`), filters Podman warnings, copies scripts to the VMs instead of piping them.
