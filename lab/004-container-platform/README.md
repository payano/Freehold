# Lab for spike #4: container platform

Code and evidence behind [docs/spikes/004-container-platform.md](../../docs/spikes/004-container-platform.md).
Lab only: the Debian 13 "hosts" are privileged systemd containers on a workstation, not VMs.

```sh
./run-spike.sh /tmp/spike4      # everything from an empty lab; evidence files land in /tmp/spike4
./lab.sh up | down              # just the lab: Pebble ACME CA, DNS, host-podman, host-docker
cd ansible
ansible-galaxy collection install -r requirements.yml -p collections
ansible-playbook host.yml                        # runtime + service account
ansible-playbook proxy.yml -e proxy=caddy        # or traefik
ansible-playbook stack.yml -e stack=whoami       # add; -e state=absent [-e purge=true] to remove
cd .. && ./check.sh && ./demo-add-remove.sh host-podman kuma
./issuance-under-load.sh host-podman 5   # new certificates while other stacks serve
./upstream-status.sh                     # upstream releases and Debian candidates
```

`evidence/` holds the outputs quoted in the write-up (files 04–16 from `run-spike.sh`, 15 from `upstream-status.sh`).
