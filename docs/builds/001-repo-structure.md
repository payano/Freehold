# Repository structure: README, write-up folders and issue templates

Issue: #1

## Summary

This task gives every spike and decision a fixed place for its result, and gives every new task a standard starting point.

- `README.md` says what Freehold is and has a new "Repository layout" table that points to each folder.
- `docs/decisions/TEMPLATE.md` (context, options considered, decision, rationale, long-term consequences, evidence, acceptance criteria, revisit when) and `docs/spikes/TEMPLATE.md` (question, context, alternatives, setup, findings, evidence, recommendation, long-term consequences, acceptance criteria, open questions) were added with the quality gates in commit `0d70e5a`. This task checked them against the issue and did not change them, because `scripts/check_docs.py` enforces exactly those section names.
- New: `.github/ISSUE_TEMPLATE/spike.md`, `.github/ISSUE_TEMPLATE/decision.md` and `.github/ISSUE_TEMPLATE/config.yml`.
- Housekeeping: `scripts/__pycache__/*.pyc` had been committed by mistake. It is now removed from the index and ignored in `.gitignore`.

## Design and alternatives

The main choice was the format of the issue templates. Whatever the format, the result has to work with two parsers that already exist. `scripts/gate.py` (`issue_criteria`) reads `^## Acceptance criteria` checkboxes from the issue body, and `scripts/tasks.py` (`depends_on`) reads `#N` references under `^## Depends on`.

### Markdown issue templates (chosen)

Files in `.github/ISSUE_TEMPLATE/*.md` with YAML front matter (`name`, `about`, `title`, `labels`, `assignees`) ([GitHub docs](https://docs.github.com/en/communities/using-templates-to-encourage-useful-issues-and-pull-requests/manually-creating-a-single-issue-template-for-your-repository)). The body is copied into the new issue exactly as written, so we control the headings.

- Pro: the `## Goal` / `## Acceptance criteria` / `## Depends on` layout is the same as in the 24 existing issues, so the gate and the task picker work without any change (Evidence, block 1).
- Pro: it is plain text. It works the same through `gh issue create --template`, in the web UI and for an agent writing the body by hand.
- Con: nothing enforces it. Someone can delete a heading or leave the criteria empty. The local gate then fails ("Issue #N has acceptance criteria (0)"), so the mistake shows up early, but at review time rather than when the issue is created.
- Con: markdown templates cannot add the issue to the project board, so board fields are set by hand. A comment in each template says so.

### YAML issue forms

Files in `.github/ISSUE_TEMPLATE/*.yml` with typed fields, required inputs and a `projects:` key that adds the issue to a board ([GitHub docs](https://docs.github.com/en/communities/using-templates-to-encourage-useful-issues-and-pull-requests/syntax-for-issue-forms)).

- Pro: required fields and the board link happen automatically.
- Con, and the reason it was rejected: GitHub renders each form field as a `### <label>` heading. Both parsers look for level-2 `## ` headings, so an issue created from a form has, as far as the gate can tell, no acceptance criteria and no dependencies (Evidence, block 2). To use forms we would have to change `gate.py` and `tasks.py`, which are gatekeeper files, and keep two heading styles working, because the 24 existing issues use `##`. That is more code and more risk in exactly the files that guard merges, all to save setting a few board fields by hand.
- Con: forms only take effect in the web UI. `gh issue create` and agents writing bodies by hand get none of the checks, and agents create most of the issues here.

### No templates, only the convention in CLAUDE.md

- Pro: no extra files.
- Con: the issue asks for templates, and without them each new issue copies the heading layout from memory. One mistake (for example `### Depends on`) quietly breaks dependency ordering in `tasks.py next`.

### Template details

- Placeholders in the templates never contain `#` followed by digits. An HTML comment under `## Depends on` is still part of that section, and `depends_on()` would read an example issue number there as a real dependency (Evidence, block 1 shows an untouched template gives `[]`).
- Each template starts with criteria that hold for every task of its type (a write-up in the right folder, at least two options compared on long-term cost), so they cannot be forgotten.
- `blank_issues_enabled: true` keeps Build and Docs tasks and bug reports possible without forcing a template that does not fit them.
- Only `config.yml` carries an SPDX header. In the `.md` templates the header would be copied into every issue created from them, and the existing `docs/*/TEMPLATE.md` files have no header either.

## How to run

Create an issue from a template:

```sh
gh issue create --template "Spike"      # or "Decision"; opens an editor with the template body
```

Or use **New issue** on GitHub and pick Spike or Decision. Then add the issue to the board and set Work type, Priority, Size, Area and Milestone.

Check the templates against the parsers again (as done in Evidence):

```sh
python3 -c "import sys; sys.path.insert(0,'scripts'); import tasks; print(tasks.depends_on(open('.github/ISSUE_TEMPLATE/spike.md').read()))"
```

## Verification

1. Parsed the front matter of both templates with PyYAML, and ran the untouched template bodies and filled-in versions through `tasks.depends_on()` and the criteria regex `gate.py` uses.
2. Ran a body shaped like an issue form (`### ` headings) through the same functions to confirm the reason for rejecting forms.
3. `yamllint` is not installed on the workstation. `config.yml` was parsed with PyYAML here, and CI's `lint` job runs `yamllint` on every tracked `.yml` file.
4. `scripts/check_docs.py` passes on this write-up, and `scripts/tasks.py gate 1` passes before review.

## Evidence

Block 1: the templates as they are and with dependencies filled in, read by the repo's own parsers:

```text
spike {'name': 'Spike', 'about': 'Answer one question in the lab and end with a written recommendation in docs/spikes/', 'title': '', 'labels': [], 'assignees': []}
  deps from untouched template: []
  criteria: [(' ', 'Write-up in docs/spikes/ with a recommendation')]
  deps after filling in #8, #9: [8, 9]
decision {'name': 'Decision', 'about': "Choose between options and record it in docs/decisions/ (needs the owner's approval)", 'title': '', 'labels': [], 'assignees': []}
  deps from untouched template: []
  criteria: [(' ', 'At least two options compared on long-term cost: upgrades, backup/restore, security, customer isolation, operations, handover'), (' ', 'Decision record in docs/decisions/ with status, rationale and "revisit when" triggers')]
  deps after filling in #8, #9: [8, 9]
```

Block 2: an issue-form-style body (`### Goal`, `### Acceptance criteria` with two checkboxes, `### Depends on` with `- #8`) through the same parsers:

```text
criteria found: []
deps found: []
```

Block 3: `config.yml` parsed:

```text
{'blank_issues_enabled': True, 'contact_links': [{'name': 'Project board', 'url': 'https://github.com/users/payano/projects/7', 'about': 'Every task, its status and what to work on next'}]}
```

## Long-term maintenance

- The heading names in the templates (`## Acceptance criteria`, `## Depends on`) are a contract with `scripts/gate.py` and `scripts/tasks.py`. Anyone who renames a heading in one place must rename it in the others in the same PR. Both templates carry a comment saying so.
- If board fields set by hand turn out to be a real source of mistakes, the cheapest fix is a `tasks.py new --type Spike` command that creates the issue from the template and sets the board fields through the GraphQL API. That keeps one heading style and covers agents as well as the web UI, which issue forms would not.
- Since `.github/` is a gatekeeper path, changes to the templates need the owner's `human-approved` label. That is intended: the templates shape every future task.
- Adding a Build template later is a copy of `spike.md` with the criteria changed. It was left out because the issue asks only for Spike and Decision.
- Nothing here needs backup or upgrades beyond the git history.

## Security

No secrets, credentials or customer data are involved. The templates and README are public by design. The changes under `.github/` only add issue templates and do not touch workflows or permissions. Because they are under `.github/`, the CI gate requires the owner's `human-approved` label before merge.

## Acceptance criteria

- [x] README.md describes what Freehold is in a few lines — evidence: README.md first paragraph (from commit d4b2044), plus the new "Repository layout" table pointing to docs/spikes, docs/decisions, docs/builds and the issue templates (see Summary)
- [x] docs/decisions/ with a short decision-record template (context, options, decision, consequences) — evidence: docs/decisions/TEMPLATE.md has Context, Options considered, Decision and Long-term consequences sections, enforced by the `decisions` entry in scripts/check_docs.py (see Summary)
- [x] docs/spikes/ with a spike write-up template (question, setup, findings, recommendation) — evidence: docs/spikes/TEMPLATE.md has Question, Setup, Findings and Recommendation sections, enforced by the `spikes` entry in scripts/check_docs.py (see Summary)
- [x] Issue templates for Spike and Decision — evidence: .github/ISSUE_TEMPLATE/spike.md and decision.md, checked against the gate's parsers in Evidence, block 1

## Known limitations

- Markdown templates do not add the issue to the project board. Board fields are set by hand after creating the issue (see Long-term maintenance for the planned fix).
- Nothing stops someone from deleting the `##` headings. The local gate catches missing criteria at review time, but not a deleted `## Depends on`.
