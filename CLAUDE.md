# Freehold

Freehold is a hosted, open-source workplace for small organisations: Samba AD for identities and domain-joined Windows/Linux computers, a VPN profile per computer, Ansible for configuration, and containerised services (Keycloak, Nextcloud, Euro-Office, …) on top.

This repo is **public**. Never commit secrets, customer data, prices or business plans.

## Finding work

Tasks live on the GitHub Projects board "Freehold project" (https://github.com/users/payano/projects/7). Use the helper script rather than querying the board by hand:

```sh
scripts/tasks.py next            # the next task to work on (read-only)
scripts/tasks.py next --claim    # claim it: assign to you + move to "In progress"
scripts/tasks.py list            # all tasks that can start now
scripts/tasks.py list --all      # every open task, including ones waiting on others
scripts/tasks.py show N          # one task with its board fields
scripts/tasks.py move N STATUS   # Backlog | Ready | "In progress" | Blocked | "Writing up" | Done
```

`next` picks from Ready first, then Backlog; skips tasks whose `## Depends on` issues are still open; and sorts by Priority (P0 first), then Milestone, then issue number.

## Working a task

1. Claim it (`scripts/tasks.py next --claim` or `claim N`). Don't start a task that is already "In progress".
2. Work through the issue's acceptance criteria.
3. If you get stuck on a decision, missing access or another task, move it to `Blocked` and comment on the issue explaining why.
4. Write the result down:
   - Spike → `docs/spikes/NNN-short-name.md` (question, setup, findings, recommendation)
   - Decision → `docs/decisions/NNN-short-name.md` (context, options, decision, consequences)
   - Build → code in the repo, plus a short note in `docs/` on how to run it
   Then move the task to `Writing up`.
5. When the write-up is committed, tick the acceptance criteria on the issue, and only then run `scripts/tasks.py move N Done` (this also closes the issue).

## Conventions

- Everything as code (Ansible). No manual steps that aren't documented.
- Samba AD DC and other core components may run natively in the base image; other services run as containers (see the decisions in `docs/decisions/` once they exist).
- Proven components in the security-critical core; custom code only as glue.
- Write in English in the repo and issues.
