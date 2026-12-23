# Freehold

A hosted, open-source workplace for small organisations: one account for Windows and Linux computers and web services, built on Samba AD, a per-computer VPN, Ansible and containerised services such as Keycloak and Nextcloud.

**Status:** early investigation. The work is tracked on the [project board](https://github.com/users/payano/projects/7); findings and decisions end up in [`docs/`](docs/).

## Repository layout

| Path | What lives there |
|---|---|
| [`docs/spikes/`](docs/spikes/) | Spike write-ups: a question answered in the lab, ending in a recommendation |
| [`docs/decisions/`](docs/decisions/) | Decision records: options compared, the choice and its long-term consequences |
| [`docs/builds/`](docs/builds/) | Build write-ups for code in this repo: design, how to run, verification |
| [`ansible/`](ansible/) | The platform itself: playbooks, roles, service definitions and schemas. Start with its [README](ansible/README.md) |
| [`lab/`](lab/) | Lab code behind spikes, one folder per issue (`NNN-short-name/`), with the evidence it produced |
| [`.github/ISSUE_TEMPLATE/`](.github/ISSUE_TEMPLATE/) | Issue templates for Spike and Decision tasks |
| [`scripts/`](scripts/) | Task helper (`tasks.py`), quality gate (`gate.py`) and write-up checker (`check_docs.py`) |

Each folder under `docs/` has a `TEMPLATE.md`; a write-up is named `NNN-short-name.md` after its issue number.

## Contributing

Every change goes through a pull request and the quality gates described in [CLAUDE.md](CLAUDE.md): a complete write-up with evidence, an independent review and green CI.

## Licence

Copyright (C) 2026 The Freehold contributors

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the [GNU General Public License](LICENSE) for more details.

SPDX-License-Identifier: `GPL-3.0-or-later`
