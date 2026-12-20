#!/usr/bin/env python3
"""Freehold quality gate.

Usage:
  scripts/gate.py local [N]   Is task N ready for review? (default: the task of the current
                              task/N-* branch). Used by 'tasks.py move N Review' and the Stop hook.
  scripts/gate.py ci          Full gate for the pull request in GITHUB_EVENT_PATH (GitHub Actions).

Local gate (ready for review):
  - on branch task/N-*, working tree clean, branch pushed
  - an open PR from that branch whose body says 'Closes #N'
  - every acceptance criterion on issue #N is ticked
  - exactly one write-up docs/<type>/NNN-*.md that passes scripts/check_docs.py
    and gives evidence for at least as many criteria as the issue has

CI gate (allowed to merge) = the local checks on the PR, plus:
  - an independent reviewer verdict 'freehold-review: APPROVED sha=<head>' for the
    current head commit (any new commit needs a new review)
  - the 'human-approved' label when the write-up is a decision, when the PR changes
    gatekeeper files, or when the PR has no task ('No-Task: <reason>')
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_docs  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
REPO = os.environ.get("GITHUB_REPOSITORY", "payano/Freehold")
HUMAN_LABEL = "human-approved"
PROTECTED_PREFIXES = (".github/", ".claude/", "scripts/gate.py", "scripts/check_docs.py",
                      "scripts/tasks.py", "CLAUDE.md")
REVIEW_RE = re.compile(r"freehold-review:\s*(APPROVED|CHANGES_REQUESTED)\s+sha=([0-9a-f]{7,40})", re.I)
CLOSES_RE = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s+#(\d+)", re.I)
NOTASK_RE = re.compile(r"^No-Task:\s*\S.{10,}", re.M)
BRANCH_RE = re.compile(r"^task/(\d+)-[a-z0-9-]+$")


def run(*args, check=True):
    r = subprocess.run(args, capture_output=True, text=True, cwd=ROOT)
    if check and r.returncode:
        raise RuntimeError(f"{' '.join(args)} failed: {r.stderr.strip()}")
    return r.stdout.strip()


class Result:
    def __init__(self):
        self.items = []

    def add(self, ok, msg):
        self.items.append((bool(ok), msg))
        return ok

    @property
    def passed(self):
        return all(ok for ok, _ in self.items)

    def report(self, title):
        print(title)
        for ok, msg in self.items:
            print(f"  {'PASS' if ok else 'FAIL'}  {msg}")
        print("Gate passed." if self.passed else "Gate FAILED. Fix the items marked FAIL.")


def is_protected(path):
    return path.startswith(PROTECTED_PREFIXES) or path.endswith("/TEMPLATE.md")


def issue_criteria(n):
    data = json.loads(run("gh", "issue", "view", str(n), "-R", REPO, "--json", "body,state"))
    body = data.get("body") or ""
    m = re.search(r"^## Acceptance criteria\s*\n(.*?)(?=^## |\Z)", body, re.S | re.M)
    items = check_docs.CRITERION_RE.findall(m.group(1)) if m else []
    unchecked = [t[:60] for mark, t in items if mark == " "]
    return len(items), unchecked, data.get("state")


def check_task(n, res):
    total, unchecked, _ = issue_criteria(n)
    res.add(total > 0, f"Issue #{n} has acceptance criteria ({total})")
    res.add(not unchecked, "Every acceptance criterion is ticked on the issue"
            + "".join(f"\n        not ticked: {u}" for u in unchecked))
    docs = sorted(ROOT.glob(f"docs/*/{n:03d}-*.md"))
    res.add(len(docs) == 1, f"Exactly one write-up docs/<type>/{n:03d}-*.md (found {len(docs)})")
    if len(docs) != 1:
        return None
    doc = docs[0]
    errors, info = check_docs.check_file(doc)
    res.add(not errors, f"Write-up {doc.relative_to(ROOT)} passes check_docs.py"
            + "".join(f"\n        - {e}" for e in errors))
    if not errors:
        res.add(info["criteria"] >= total,
                f"Write-up gives evidence for every criterion ({info['criteria']}/{total})")
    return doc


def local(n=None):
    res = Result()
    branch = run("git", "rev-parse", "--abbrev-ref", "HEAD")
    m = BRANCH_RE.match(branch)
    if n is None:
        if not m:
            print(f"Not on a task branch (current: {branch}). Use: scripts/gate.py local N")
            return False
        n = int(m.group(1))
    res.add(m and int(m.group(1)) == n, f"On branch task/{n}-<name> (current: {branch})")
    res.add(not run("git", "status", "--porcelain"), "Working tree clean (everything committed)")
    ahead = run("git", "rev-list", "--count", "@{u}..HEAD", check=False)
    res.add(ahead == "0", "Branch pushed to origin (no unpushed commits)"
            + ("" if ahead else ": branch has no upstream, run 'git push -u origin HEAD'"))
    prs = json.loads(run("gh", "pr", "list", "-R", REPO, "--head", branch, "--state", "open",
                         "--json", "number,body", check=False) or "[]")
    linked = [p for p in prs if any(int(x) == n for x in CLOSES_RE.findall(p.get("body") or ""))]
    res.add(linked, f"Open PR from {branch} whose body says 'Closes #{n}'")
    check_task(n, res)
    res.report(f"Local gate for task #{n}")
    return res.passed


def latest_review(data, head):
    events = []
    for r in data.get("reviews", []):
        events.append((r.get("submittedAt") or "", r.get("body") or ""))
    for c in data.get("comments", []):
        events.append((c.get("createdAt") or "", c.get("body") or ""))
    verdict = None
    for _, body in sorted(events):
        for v, sha in REVIEW_RE.findall(body):
            if head.startswith(sha.lower()):
                verdict = v.upper()
    return verdict


def ci():
    res = Result()
    event = json.load(open(os.environ["GITHUB_EVENT_PATH"]))
    num = event["pull_request"]["number"]
    data = json.loads(run("gh", "pr", "view", str(num), "-R", REPO, "--json",
                          "body,labels,headRefOid,headRefName,files,reviews,comments"))
    body = data.get("body") or ""
    labels = {lab["name"] for lab in data.get("labels", [])}
    files = [f["path"] for f in data.get("files", [])]
    head = data["headRefOid"]
    human_reasons = []

    protected = [f for f in files if is_protected(f)]
    if protected:
        human_reasons.append("changes gatekeeper files: " + ", ".join(protected))

    m = CLOSES_RE.search(body)
    if m:
        n = int(m.group(1))
        res.add(re.match(rf"^task/{n}-", data["headRefName"]),
                f"Branch is named task/{n}-<name> (got {data['headRefName']})")
        doc = check_task(n, res)
        if doc is not None and doc.parent.name == "decisions":
            human_reasons.append("it is a decision")
        verdict = latest_review(data, head)
        res.add(verdict == "APPROVED",
                f"Independent reviewer approved head commit {head[:7]} (latest verdict: {verdict or 'none'})")
    else:
        res.add(NOTASK_RE.search(body), "PR links a task ('Closes #N') or explains 'No-Task: <reason>'")
        human_reasons.append("it has no task")

    if human_reasons:
        res.add(HUMAN_LABEL in labels,
                f"Label '{HUMAN_LABEL}' set by the human, because " + "; ".join(human_reasons))
    res.report(f"CI gate for PR #{num}")
    return res.passed


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    try:
        if argv[0] == "local":
            return 0 if local(int(argv[1].lstrip("#")) if len(argv) > 1 else None) else 1
        if argv[0] == "ci":
            return 0 if ci() else 1
    except RuntimeError as e:
        print(f"Gate could not run: {e}")
        return 2
    print(__doc__)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
