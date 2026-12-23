# Ansible base structure: one command from fresh Debian to running services

Issue: #3

## Summary

`ansible-playbook -i INVENTORY/hosts.yml site.yml` takes fresh Debian 13 hosts to a customer's desired state. The code is in [`ansible/`](../../ansible/), and [`ansible/README.md`](../../ansible/README.md) is the manual.

- **Service definitions** (`services/*.yml`) describe each service in a machine-readable way. Seven are included: five native base components, the proxy (Caddy) and a small test service.
- **Desired state** (`customers/NAME/state.yml`) is plain data per customer, in a private inventory. `tools/freehold_state.py` checks it against JSON Schemas and a set of rules, and works out what each host must run. The playbooks use this tool, and an admin interface (#53, #54) can use the same one.
- **Secrets** are encrypted with SOPS and age, in a separate file per customer.
- **Roles:** `base` (accounts, SSH, firewall, Podman, update job), `stack` (deploys any containerised service from its definition) and `proxy` (Caddy).
- **`freehold-host`** on each host runs health checks, checks containers against the platform rules, and does the nightly image update.

The proxy, the host firewall and "one play that applies all stacks" are included because spike #4 left them to this task.

## Design and alternatives

### Service logic: one generic role driven by definitions (chosen)

A containerised service is a data file. The `stack` role turns it into quadlets, networks, secrets and environment files.

- Pro: hardening (read-only root, no capabilities, no `tmpcopyup`) is written once and applies to every service.
- Pro: playbooks, update job, backup (#6), monitoring (#7) and the admin interface read the same file.
- Con: the definition format is ours, so we must maintain it. Services that need more get a role of their own, as the proxy does.

### Service logic: one Ansible role per service

The usual Ansible layout, with roles named `keycloak`, `nextcloud` and so on.

- Pro: familiar, with no format to learn.
- Con: version, health check and backup would be spread over variables and tasks, so another program could not read them reliably. Every role would also repeat the quadlet and hardening code.
- Rejected as the default, but still possible through a definition's `role` field.

### Secrets: SOPS with age (chosen) or Ansible Vault

| | SOPS + age | Ansible Vault |
|---|---|---|
| Keys | public keys. Each operator has their own, plus an offline recovery key | one shared password per vault |
| Removing a person | remove their key, `sops rotate` | new password for everyone |
| Separate customers | one rule per customer in `.sops.yaml` | one password per customer, to be shared and stored |
| Readable without the key | names, not values. So the validator can check that a referenced secret exists without decrypting anything | nothing, when the whole file is encrypted |
| Extra software | the `sops` binary (not in Debian) and the `community.sops` collection | none |

Vault's advantage is that it needs nothing extra. SOPS wins on handover and customer separation, which matter for longer.

### Validation: JSON Schema and one Python tool (chosen) or Ansible `assert` tasks

Assertions need no extra code, but an admin interface could only use them by running Ansible, and rules across files become hard-to-read Jinja. The tool is about 300 lines with unit tests, and depends on `jsonschema` and PyYAML.

### Update job: pull per container (chosen) or `podman auto-update`

Decision #5 describes the job with `podman auto-update --rollback=false`. That command updates every labelled container and has no option to leave one out (Evidence, block 7), but this issue requires unhealthy stacks to be skipped. The job therefore pulls and restarts per container, in the decision's order and with its `:previous` tag. The decision's temporary `:running` tag is not needed, for the reason in the next section. The `AutoUpdate` label is no longer used at all. That also removes the path in CVE-2026-121885, which decision #5 lists as a remaining risk.

### Image names: one local name per container (chosen) or the published name

All containers of the service account share one image store. If units used the published name, an update of one stack would change what every other stack on the same image starts next, also a paused or unhealthy one. PostgreSQL would be the usual case. Each container therefore runs from `localhost/freehold/CONTAINER:current`, which only its own deployment, update or rollback moves. Refusing shared names in the validator would also be safe, but then Keycloak and Nextcloud could not use the same PostgreSQL image.

### Putting changes into use: compare with what was last applied (chosen) or Ansible handlers

Handlers and "restart if changed" act only in the run that wrote the file. If that run fails first, the next one reports success while sshd, the firewall or a container still runs with the old files. `freehold-host` remembers, for each of them, which files were in use at the last successful restart or reload, and repeats it when a file has been written since. `force_handlers` would not cover a lost connection.

### Units under `/etc`, not in the account's home

Spike #4 put quadlets in `~freehold/.config`. They are now root-owned in `/etc/containers/systemd/users/5000/`. A process that escapes a container runs as `freehold`. In the home directory it could rewrite its own units to survive, or place symbolic links that make Ansible, running as root, overwrite system files.

### Other choices

- **Fixed IDs:** UID and GID 5000, subordinate range 400000–465535. This is above the ranges `useradd` hands out to the first four accounts and below the range systemd-nspawn uses. If a host already conflicts, the playbook stops instead of renumbering.
- **One firewall file:** `/etc/nftables.conf` holds the filter and the proxy redirect, both generated from the definitions' `ports`. Spike #4 needed a separate unit to restore its redirect after a reload; this does not.
- **Environment files instead of `Environment=` lines:** Podman reads them literally, so a setting cannot break out into the unit.
- **Reviewed versions:** `supported_versions` lets one customer be upgraded before the others, but only to versions listed in this repository.

## How to run

[`ansible/README.md`](../../ansible/README.md) covers setting up the machine that runs Ansible, creating an inventory, secrets, rollback and adding a service. In short:

```sh
cd ansible
ansible-playbook -i INVENTORY/hosts.yml validate.yml                          # check only, contacts no host
ansible-playbook -i INVENTORY/hosts.yml site.yml --limit customer_NAME        # everything
python -m unittest discover -s tests                                          # unit tests
```

The lab needs only Docker and `/dev/kvm`:

```sh
lab/003-ansible-base/run.sh        # fresh VMs, all tests, evidence files
```

## Verification

The Proxmox lab (#2) does not exist yet, so [`lab/003-ansible-base/`](../../lab/003-ansible-base/) starts two new VMs from Debian's official cloud image with QEMU/KVM. They belong to two customers, `alfa` and `beta`. `beta1` has two extra accounts from the start, so that `useradd` would hand out different ID ranges on the two hosts. The machine that runs Ansible is a container set up as the README describes. It also runs a registry whose image tags the tests can move, and Pebble as the certificate authority.

`run.sh` does the following:

1. Runs `base.yml` twice on the fresh `alfa1` and `site.yml` twice on the fresh `beta1`. The second runs must report `changed=0`.
2. `tests/base.sh`: IDs, timers, health, platform rules, certificates, firewall and secrets.
3. `tests/update.sh`: the update job with a missing backup, a normal update, an unhealthy stack, a faulty image, a rollback, and a second stack on the same image with updates paused.
4. `tests/interrupted.sh`: runs that fail after writing files, and whether the next run completes them.
5. `tests/change.sh`: invalid desired state, a setting containing template code, and services switched off and on.
6. `tests/reboot.sh`: both hosts are restarted and must recover without Ansible.

In addition, 32 unit tests cover the validator and the order of events in the host tool, including an interrupted update. CI runs them on every PR (#59).

## Evidence

One `run.sh` from fresh VMs on 2026-12-23. All 99 checks and 32 unit tests passed. Full output: [`lab/003-ansible-base/evidence/`](../../lab/003-ansible-base/evidence/). "expected: fail" marks checks where failing is the correct result.

**1. Fresh VM to finished, and nothing changes the second time** (files 01 to 03b)

```text
01-base-first.txt:       alfa1 : ok=33 changed=20 unreachable=0 failed=0
02-base-second.txt:      alfa1 : ok=33 changed=0  unreachable=0 failed=0
02b-site-after-base.txt: alfa1 : ok=80 changed=31 unreachable=0 failed=0
03-site-first.txt:       beta1 : ok=60 changed=37 unreachable=0 failed=0
03b-site-second.txt:     beta1 : ok=60 changed=0  unreachable=0 failed=0
```

**2. Same IDs on hosts that started out different** ([04-base.txt](../../lab/003-ansible-base/evidence/04-base.txt))

```text
# beta1 had two more accounts before Ansible ran:
anna:100000:65536
bo:165536:65536
debian:231072:65536
    uid=5000(freehold) gid=5000(freehold) groups=5000(freehold)
    freehold:400000:65536
    freehold:400000:65536
PASS same UID, GID and subordinate ranges on both hosts (expected: ok)
             1     400000      65536
PASS Podman really uses the range (expected: ok)
```

In [01-base-first.txt](../../lab/003-ansible-base/evidence/01-base-first.txt) the ranges are written before the "Packages" task installs Podman.

**3. Podman's timer is masked, ours runs** (04-base.txt, the same for `beta1`)

```text
    masked
PASS alfa1: podman-auto-update.timer is off for root (expected: fail)
    masked
PASS alfa1: podman-auto-update.timer is off for the service account (expected: fail)
    enabled
    active
PASS alfa1: freehold-update.timer is on (expected: ok)
```

**4. The update job** ([05-update-job.txt](../../lab/003-ansible-base/evidence/05-update-job.txt), shortened)

```text
    ALERT pgdemo: backup failed ([Errno 2] No such file or directory: '/usr/local/sbin/freehold-backup')
PASS no backup command yet (#6), so no update (expected: fail)
PASS still 17.5 (expected: ok)
    pgdemo: updated (pgdemo-db)
PASS backup works, so the update runs (expected: ok)
PASS 17.6 runs (expected: ok)
PASS 17.5 is kept as :previous (expected: ok)
PASS the worker on the same image moved too (expected: ok)
# pgtwo uses the same image name, with updates paused
PASS pgtwo still runs 17.5 (expected: ok)
PASS restart pgtwo (expected: ok)
PASS still 17.5 (expected: ok)
PASS next daily run, nothing new (expected: ok)
PASS 17.5 is still :previous (expected: ok)
# an unhealthy stack is skipped
    ALERT pgdemo: skipped (unhealthy before the update: health command failed: ...)
PASS still 17.6 (expected: ok)
# a faulty image
    ALERT pgdemo: update failed (pgdemo-db.service is activating)
PASS the job reports the broken update (expected: fail)
    ALERT pgdemo: skipped (unhealthy before the update: pgdemo-db.service is activating)
PASS next daily run skips it (expected: fail)
PASS the last good image is still :previous (expected: ok)
# roll back through the desired state
PASS 17.6 runs again (expected: ok)
PASS the data survived (expected: ok)
PASS restart pgtwo (expected: ok)
PASS pgtwo is untouched by the rollback (expected: ok)
```

**5. Invalid desired state stops before any host is contacted** ([06-desired-state.txt](../../lab/003-ansible-base/evidence/06-desired-state.txt), shortened; "not contacted" is checked against the SSH log on `beta1`)

```text
    state: services.proxy.settings: acme_email: 'not an address' does not match ...
PASS refused, and beta1 was not contacted: a setting that breaks its schema
    state: services.openssh: is part of every host and cannot be switched off
PASS refused, and beta1 was not contacted: switching off a native base component
    state: services.whoami: host 'alfa1' is not in group customer_beta
PASS refused, and beta1 was not contacted: another customer's host
    Name: {{ lookup('pipe', 'touch /work/pwned') }} %h $HOME 'q'
PASS the text arrives unchanged (expected: ok)
PASS and was not executed (expected: fail)
```

The same file shows services switched off and on without restarting the proxy, and the proxy itself removed and added again.

**6. Secrets and platform rules** (04-base.txt)

```text
    pgdemo-database: ENC[AES256_GCM
PASS encrypted in the inventory, name readable (expected: ok)
PASS the value is in no definition, unit or log on the host (expected: ok)
PASS the container does not have it in its environment (expected: fail)
PASS alfa1: containers within the platform rules (expected: ok)
PASS the audit is not blind: Podman's default tmpfs has tmpcopyup (expected: ok)
PASS the service account cannot change its own units (expected: fail)
    X-Forwarded-For: 10.79.0.1
PASS whoami.alfa.lab.test: verified certificate, real client address (expected: ok)
```

**7. `podman auto-update` in Debian 13 cannot leave a container out** (04-base.txt)

```text
Options:
      --authfile string   Path to the authentication file. Use REGISTRY_AUTH_FILE environment variable to override
      --dry-run           Check for pending updates
      --format string     Change the output format to JSON or a Go template
      --rollback          Rollback to previous image if update fails (default true)
      --tls-verify        Require HTTPS and verify certificates when contacting registries (default true)
```

**8. Definition rules** ([08-unit-tests.txt](../../lab/003-ansible-base/evidence/08-unit-tests.txt), shortened)

```text
test_auto_update_without_backup_or_health_check_is_refused (test_host.UpdateTest...) ... ok
test_run_cut_off_before_the_restart_is_finished (test_host.UpdateTest...) ... ok
test_auto_update_needs_backup_and_health_check (test_state.StateTest...) ... ok
test_every_volume_needs_a_backup (test_state.StateTest...) ... ok
test_secrets_file_must_be_encrypted (test_state.StateTest...) ... ok
Ran 32 tests in 0.455s
OK
7 service definitions are valid
```

**9. After a reboot** ([07-reboot.txt](../../lab/003-ansible-base/evidence/07-reboot.txt)): all services on both hosts were healthy about 15 seconds after boot, without Ansible.

**10. A run that fails midway is completed by the next one** ([09-interrupted.txt](../../lab/003-ansible-base/evidence/09-interrupted.txt), shortened)

```text
PASS run 1 stops in the base, after writing the sshd file (expected: fail)
    PasswordAuthentication no
PASS file says no (expected: ok)
    denied (publickey,password)
PASS but sshd still offers passwords (expected: ok)
PASS run 2 stops in whoami, after writing its environment (expected: fail)
    denied (publickey)
PASS sshd offers keys only (expected: ok)
PASS port 9999 is closed (expected: fail)
PASS but the container does not (expected: fail)
PASS run 3 stops in the proxy, after writing its routes (expected: fail)
PASS the container has the new name (expected: ok)
PASS Caddy still has the old configuration (expected: fail)
PASS run 4 completes (expected: ok)
PASS Caddy has the new configuration (expected: ok)
PASS a fifth run changes nothing (expected: ok)
```

Faults found on the way, now fixed: the first review showed that an update changed the image of other stacks and that interrupted runs were not completed (blocks 4 and 10). The lab showed that Ansible read the customers' files as inventory when given a directory instead of `hosts.yml`.

Upstream documentation: [quadlet search paths](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html), [SOPS](https://getsops.io/docs/), [Ansible Vault](https://docs.ansible.com/ansible/latest/vault_guide/index.html).

## Long-term maintenance

- **Upgrades:** the tools on the Ansible machine are pinned in `requirements.txt`, `requirements.yml` and the README. Raise them on purpose and run the lab afterwards. Service versions change through `supported_versions`, one customer at a time.
- **Debian 14:** the base refuses any other release than 13. Moving means changing that check, running the lab on the new image, and dropping the aardvark-dns workaround in `freehold-host`.
- **Backup/restore:** hosts hold nothing that Ansible cannot recreate, except volumes and native state. The definitions say what to back up, and #6 implements it. The private inventory and the age recovery key must be backed up separately, because without them no customer can be rebuilt.
- **Monitoring:** #7 can read `freehold-host health`, the failed state of `freehold-update.service`, `ALERT` lines in the journal and `update-status.json`.
- **What breaks first:** probably the proxy at a Caddy upgrade, because its generated configuration is adjusted (spike #4, finding 8). Caddy is therefore pinned to an exact version. Next is an image that starts needing a new writable path or capability; the health check then fails and the update job reports it.
- **Changing the definition format:** the schema, the resolver, the `stack` role and `freehold-host` must change together. The lab run catches a mismatch.
- **Customer isolation:** one group, one directory and one set of keys per customer. A state file cannot name another customer's host.
- **Handover:** a new operator needs the private inventory, their own age key added by someone who has access, and the README.
- **Operating cost:** a run without changes takes about 1.5 minutes for two hosts.

## Security

- **Secrets:** encrypted in the inventory, sent to the host over SSH, and stored by `podman secret`. Podman's store is not encrypted, but only root and the `freehold` account can read it. Containers get secrets as files, never as environment variables. The validator refuses a secrets file that is not encrypted, and settings with names that look like secrets.
- **Desired state is untrusted input.** Ansible does not evaluate templates in it, which the lab tests with a value that would run a command. This matters once an admin interface writes the file.
- **Containers:** rootless, read-only, no capabilities unless declared, no new privileges and no `tmpcopyup` (decision #5, condition 6). `freehold-host audit` checks the running containers' real configuration at every deployment.
- **Host:** SSH accepts keys only, incoming traffic is dropped by default, and ports below 1024 are reserved for root. The `freehold` account has no password and no login shell.
- **Remaining risk:** all stacks on a host share one account, as decision #5 accepted. Whoever can change the inventory controls the hosts, so it needs the same protection as administrator accounts.

## Acceptance criteria

- [x] Repo layout with roles (e.g. base, proxy, samba-ad, keycloak, nextcloud, backup, monitoring) — evidence: `ansible/roles/` has base, proxy and stack; the table in ansible/README.md, "Layout", gives the place of every other component and the task that builds it (see also Known limitations)
- [x] Inventory structure with one group per customer — evidence: `ansible/inventories/example/hosts.yml`; the lab runs groups `customer_alfa` and `customer_beta`, and a host outside the group is refused (Evidence, block 5)
- [x] Secrets handled with Ansible Vault or sops; no secrets in the public repo — evidence: SOPS with age, compared with Vault under Design; Evidence, block 6. Real inventories are private, and lab secrets are generated in the lab's volume
- [x] A 'base' playbook runs idempotently against a fresh Debian VM — evidence: Evidence, block 1 (`base.yml` on fresh `alfa1`: changed=20, then changed=0)
- [x] Each service has a machine-readable definition (name, version, enabled, health check, settings) that the playbooks read, so an admin interface (#53, #54) can use the same definition — evidence: `ansible/services/*.yml` and `ansible/schemas/service.schema.json`; `enabled` is per customer in `state.yml`, because it differs between customers; Evidence, blocks 5 and 8
- [x] Desired state per customer lives in versioned data files, separate from playbook logic, and is validated against a schema before anything is applied — evidence: `customers/NAME/state.yml` and `ansible/schemas/customer.schema.json`; Evidence, block 5 (refused before any host was contacted)
- [x] Secrets are stored separately from settings; settings only refer to them by name — evidence: `secrets.sops.yml` beside `state.yml`; Evidence, blocks 6 and 8 (unknown names, unencrypted files and settings that look like secrets are refused)
- [x] Ansible sets the UID, GID and subordinate ID ranges (`/etc/subuid`, `/etc/subgid`) of the `freehold` account to the same fixed values on every host, before Podman is first used (#5) — evidence: Evidence, block 2, and `roles/base/tasks/account.yml`, which runs before the packages are installed
- [x] `podman-auto-update.timer` is disabled and replaced by one update job per host: back up, tag the running images for rollback, update, run health checks; a failed backup stops the update (#5) — evidence: Evidence, blocks 3 and 4; the backup command itself comes with #6
- [x] A stack can only use automatic image updates if its definition declares a backup and a health check (#5) — evidence: Evidence, block 8; refused by the schema, and again by the update job on the host
- [x] The update job runs each stack's health check before updating and skips unhealthy stacks with an alert, so a faulty image never replaces the last good rollback image (#5) — evidence: Evidence, block 4, "an unhealthy stack is skipped" and "a faulty image"

## Known limitations

- **Stacks with data are not updated automatically until #6 delivers `freehold-backup`.** Until then the job stops and reports it every night on hosts where a service has automatic updates. No service included here has them switched on.
- Alerts end up in the journal and a failed unit. #7 must deliver them to someone.
- Roles for Samba, Keycloak, Nextcloud, backup and monitoring are not created empty. The README shows where each belongs, and their own tasks build them.
- Decision #5 still names `podman auto-update --rollback=false`, `AutoUpdate=registry` and the `:running` tag. It should point here, in a change the owner approves.
- Switching the proxy off or changing its sockets briefly interrupts name resolution between containers on that host.
- `site.yml` waits for a running update job before it restarts containers, but it may already have written new files. The next run is correct either way.
- SSH is open to all addresses. Restricting it belongs with the VPN (#15, #16).
- A proxy with no routed service at all leaves HTTPS requests unanswered instead of refusing them.
- Not tested here: IPv6 and a real public certificate authority.
