#!/usr/bin/env python3
"""PreToolUse guard: stops agents from going around the Freehold quality gates.

Denied (Bash): closing issues, merging PRs (except arming auto-merge), approving PRs,
setting the human-approved label, pushing to main, force pushes, --no-verify,
editing board fields or branch protection directly.
Allowed (Bash, main session only): exactly 'gh pr edit N --add-label human-approved', so the
owner can say "ship it" and the agent ships. Subagents are denied.
Asked (Edit/Write): changes to gatekeeper files (hooks, CI, gate scripts, CLAUDE.md, templates).
"""
import json
import os
import re
import sys

DENY_BASH = [
    (r"\bgh\s+issue\s+close\b",
     "Issues close when their PR merges with every gate green. Don't close them by hand."),
    (r"\bgh\s+pr\s+merge\b(?!.*--auto)",
     "Agents don't merge. Arm auto-merge with 'gh pr merge --auto --squash'; GitHub merges when all gates pass."),
    (r"\bgh\s+pr\s+merge\b.*--admin",
     "--admin bypasses branch protection."),
    (r"\bgh\s+pr\s+review\b.*(--approve|\s-a\b|--request-changes|\s-r\b)",
     "Use 'gh pr review N --comment' with the freehold-review verdict marker; GitHub approvals are for humans."),
    (r"\b(gh|curl)\b[^\n]*human-approved",
     "The human-approved label is set by the human owner only. To have an agent set it, the owner "
     "says so and the agent runs exactly 'gh pr edit N --add-label human-approved' as its own command."),
    (r"\bgit\s+push\b[^|;&]*\b(main|master)\b",
     "Never push to main. Push your task branch and open a PR."),
    (r"\bgit\s+push\b[^|;&]*(\s--force(?!-with-lease)\b|\s-f\b)",
     "No force pushes. Use --force-with-lease on your own task branch if you must rewrite it."),
    (r"--no-verify\b",
     "Don't skip hooks."),
    (r"\bgh\s+project\s+(item-edit|item-archive|item-delete|field-create|field-delete|delete|edit)\b",
     "Change task status with scripts/tasks.py so the gate runs."),
    # Read-only API calls (GET, the default) are fine; writes to these endpoints are not.
    # gh api switches to POST when given -f/-F/--field/--raw-field/--input.
    (r"(?i)\bgh\s+api\b(?=[^\n]*(protection|/merges?\b|rulesets|/labels|/reviews\b))"
     r"(?=[^\n]*(\s(-X|--method)\s*=?\s*(POST|PUT|PATCH|DELETE)\b|\s(-f|-F|--field|--raw-field|--input)\b))",
     "Branch protection, rulesets, labels, reviews and merges are not changed through the API by agents."),
    (r"(?i)\bgh\s+api\s+graphql\b[^\n]*\bmutation\b",
     "GraphQL mutations can change the board, labels, reviews or protection. Use scripts/tasks.py and the PR flow."),
    (r"\bgh\s+(label\s+(create|edit|delete)|repo\s+edit|ruleset)\b",
     "Repository settings and labels are changed by the human owner."),
    (r"\bgit\s+(config\b.*core\.hooksPath|update-ref\s+refs/heads/main)",
     "Don't rewire git hooks or move main."),
]

# The one way an agent may set human-approved: this exact command, nothing chained to it.
# It runs without a prompt, so the owner can say "ship it" and the agent ships. The
# safeguard is the rule in CLAUDE.md (only when the owner asked for that PR) plus the
# subagent block below: only the main session, which talks to the owner, may run it.
OWNER_APPROVAL_RE = re.compile(r"^\s*gh\s+pr\s+edit\s+(\d+)\s+--add-label\s+human-approved\s*\Z")

PROTECTED = (".claude/", ".github/", "scripts/gate.py", "scripts/check_docs.py",
             "scripts/tasks.py", "CLAUDE.md")


def out(decision, reason):
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": decision,
        "permissionDecisionReason": f"Freehold gatekeeper: {reason}",
    }}))
    sys.exit(0)


def main():
    data = json.load(sys.stdin)
    tool = data.get("tool_name", "")
    inp = data.get("tool_input") or {}

    if tool == "Bash":
        cmd = inp.get("command", "")
        m = OWNER_APPROVAL_RE.match(cmd)
        if m:
            if data.get("agent_id"):
                out("deny", "subagents don't set human-approved. Only the main session does, "
                            "when the owner says to ship that PR.")
            out("allow", f"setting human-approved on PR #{m.group(1)} because the owner said to ship it.")
        for pattern, reason in DENY_BASH:
            if re.search(pattern, cmd):
                out("deny", reason)
        return

    if tool in ("Edit", "Write", "NotebookEdit", "MultiEdit"):
        path = inp.get("file_path") or inp.get("notebook_path") or ""
        root = os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd()
        rel = os.path.relpath(os.path.abspath(path), root) if path else ""
        if rel.startswith(PROTECTED) or rel.endswith("/TEMPLATE.md"):
            out("ask", f"{rel} is a gatekeeper file. Changing it weakens or alters the quality gates; "
                       "the owner must approve, and the PR needs the human-approved label.")


if __name__ == "__main__":
    main()
