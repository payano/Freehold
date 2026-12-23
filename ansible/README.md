# Freehold Ansible

One command brings every host of a customer to its desired state:

```sh
ansible-playbook -i INVENTORY/hosts.yml site.yml --limit customer_NAME
```

It validates the desired state first and contacts no host if anything is wrong. Why it is built this way is in [docs/builds/003-ansible-base.md](../docs/builds/003-ansible-base.md).

## Layout

| Path | What |
|---|---|
| `site.yml` | everything: validate, base, services, removal of what is switched off |
| `base.yml` | validate and the common base only |
| `services/NAME.yml` | service definitions: version, settings, secrets needed, health check, backup, containers. No customer data |
| `schemas/` | JSON Schema for service definitions and for a customer's desired state |
| `tools/freehold_state.py` | validates both and resolves what each host must run |
| `roles/base` | accounts, packages, SSH, firewall, Podman, the host tool and the update job |
| `roles/stack` | deploys or removes any service with containers from its definition |
| `roles/proxy` | Caddy's configuration and sockets, around `stack` |
| `inventories/example` | the structure to copy for a real, **private** inventory |
| `tests/` | unit tests: `python -m unittest discover -s tests` |

Where planned components go:

| Component | Where | Task |
|---|---|---|
| Keycloak, Nextcloud, Euro-Office | `services/NAME.yml` with the `stack` role; a role of their own only for what a definition cannot express | #22, #23, #24 |
| Samba AD | `services/samba-ad.yml` (native) and `roles/samba_ad` | #8 |
| Backup | `services/restic.yml` (native) and `roles/backup`, which installs `freehold-backup` | #6 |
| Monitoring | agent: native definition and `roles/monitoring`; servers: ordinary services | #7 |

## The machine that runs Ansible

Needs Python 3.13 or newer (Debian 13 has it), [SOPS](https://github.com/getsops/sops) 3.13 and age.

```sh
python3 -m venv ~/freehold-venv && . ~/freehold-venv/bin/activate
pip install -r requirements.txt
ansible-galaxy collection install -r requirements.yml -p collections
sudo apt install age
curl -fsSLO https://github.com/getsops/sops/releases/download/v3.13.3/sops-v3.13.3.linux.amd64
echo "e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b  sops-v3.13.3.linux.amd64" | sha256sum -c
sudo install -m 755 sops-v3.13.3.linux.amd64 /usr/local/bin/sops
```

## Inventory

A real inventory is a **private** git repository, never this one:

```text
hosts.yml                          one group per customer: customer_NAME
.sops.yaml                         which keys can open which customer's secrets
customers/NAME/state.yml           desired state: services, versions, settings
customers/NAME/secrets.sops.yml    encrypted secrets
```

Always give Ansible the file `hosts.yml`, not the directory: with a directory it would also read the customers' files as inventory.

A host must be a fresh Debian 13 that accepts an SSH key for a user that is root or can use sudo. **SSH passwords are switched off by the base**, so check that the key works first.

## Desired state

`state.yml` is plain data. Ansible never evaluates templates in it, so it is safe for a program to write. For each service:

| Field | Meaning |
|---|---|
| `enabled` | on or off. Off removes the containers and keeps the data |
| `hosts` | where it runs |
| `version` | optional: one of the definition's `supported_versions`, to upgrade one customer at a time |
| `auto_update: false` | pause automatic image updates |
| `rollback: [CONTAINER]` | run these containers from the image kept before the last update. Pauses updates of the service |
| `settings` | what the definition allows |
| `secrets` | slot in the definition → name in `secrets.sops.yml` |

Check it without contacting any host: `ansible-playbook -i INVENTORY/hosts.yml validate.yml`.

## Secrets

```sh
age-keygen -o ~/.config/sops/age/keys.txt    # once per operator; prints the public key
```

Put the public keys in `.sops.yaml`, one rule per customer. Always list a second, offline recovery key: without a private key the secrets are lost. Then, from the root of the inventory:

```sh
sops customers/NAME/secrets.sops.yml                  # create or edit; flat "name: value" pairs, values quoted
sops updatekeys customers/NAME/secrets.sops.yml       # after changing .sops.yaml
sops rotate -i customers/NAME/secrets.sops.yml        # new data key, after removing someone
```

Someone who is removed can still read old versions in git, so also change the secrets themselves.

## Updates and rollback

`freehold-update.timer` runs `freehold-host update` every night: health check, backup, pull, restart, health check. Podman's own timer is masked.

- **Image names:** a container runs from `localhost/freehold/CONTAINER:current`. Only its own deployment, update or rollback moves that name, so services can share a published image.
- **Backup contract:** before an update the job runs `/usr/local/sbin/freehold-backup SERVICE` as root. Exit code 0 means the backup is safe. Any other result, or no such command, stops all updates on the host. The definition's `backup` field is in `/etc/freehold/services/SERVICE.json`.
- **Alerts:** journal lines with priority `err` starting with `ALERT`, a failed `freehold-update.service`, and `/var/lib/freehold/update-status.json`.
- **Going back:** add `rollback: [CONTAINER]` to the service and run `site.yml`. If the new version has already changed its data, also restore the backup taken before the update.
- **Going forward again:** when a good image is published, remove `rollback` and run `site.yml`. It fetches the image again, so do not do this while the faulty one is still published.

On a host, as root: `freehold-host health`, `freehold-host audit`. Podman as the service account:

```sh
cd / && runuser -u freehold -- env XDG_RUNTIME_DIR=/run/user/5000 \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/5000/bus podman ps
```

To delete a removed service's data for good, run `podman volume rm SERVICE-VOLUME` and `podman secret rm SERVICE-SLOT` that way.

## Fixed IDs

The `freehold` account has UID and GID 5000 and the subordinate range 400000–465535 on every host, because files in volumes belong to those numbers. The base stops if another account has them, or if `freehold` exists with other numbers. Never change them on a host with data. On a host without data, remove or renumber the conflicting account and run the playbook again.

## Adding a service

1. Write `services/NAME.yml`; `schemas/service.schema.json` describes every field. A health check and a backup are required, and every volume must be covered by the backup.
2. `python3 tools/freehold_state.py services --services services`
3. Switch it on in a test customer's `state.yml` and run `site.yml`. `freehold-host audit` checks the result against the platform rules.

If the service may need more than 60 seconds to start, for example to migrate its database, set `health_timeout`.

Containers run with a read-only root and no capabilities. Add only what the image needs, with `tmpfs`, `volumes` and `capabilities`.
