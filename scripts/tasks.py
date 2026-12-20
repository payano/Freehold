#!/usr/bin/env python3
"""Freehold task helper for humans and agents, built on the GitHub Projects board.

Usage:
  scripts/tasks.py next              Show the next task to work on (does not change anything)
  scripts/tasks.py next --claim      Claim it: assign, move to "In progress", create branch task/N-name
  scripts/tasks.py list [--all]      List open tasks that are ready to start (--all: every open task)
  scripts/tasks.py show N            Show issue #N with its board fields
  scripts/tasks.py claim N           Claim a specific task (same as next --claim)
  scripts/tasks.py gate [N]          Run the local quality gate (see scripts/gate.py)
  scripts/tasks.py move N STATUS     Move #N to Backlog, Ready, "In progress", Blocked or "Writing up".
                                     Review: only when the local gate passes.
                                     Done: refused. A task is Done when its PR merges with all gates green.

How "next" picks a task:
  1. Only open issues in status Ready, or Backlog if nothing is Ready.
  2. Skips issues whose "## Depends on" section lists an issue that is still open.
  3. Sorts by Priority (P0 first), then Milestone (0 – Lab first), then issue number.

Requires: gh (logged in, with the "project" scope) and python3.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

REPO = "payano/Freehold"
OWNER = "payano"
PROJECT = "7"
PROJECT_ID = "PVT_kwHOAHqH1s4Bwj_k"

PRIO_ORDER = {"P0": 0, "P1": 1, "P2": 2}
PICKABLE = ("Ready", "Backlog")


def gh(*args):
    r = subprocess.run(["gh", *args], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"gh {' '.join(args)} failed:\n{r.stderr.strip()}")
    return r.stdout


def load_items():
    data = json.loads(gh("project", "item-list", PROJECT, "--owner", OWNER,
                         "--format", "json", "--limit", "500"))
    states = {i["number"]: i["state"] for i in json.loads(
        gh("issue", "list", "-R", REPO, "--state", "all", "--limit", "1000",
           "--json", "number,state"))}
    items = []
    for it in data["items"]:
        c = it.get("content") or {}
        if c.get("type") != "Issue" or "number" not in c:
            continue
        n = c["number"]
        items.append({
            "id": it["id"],
            "number": n,
            "title": c.get("title", ""),
            "body": c.get("body", ""),
            "url": c.get("url", ""),
            "state": states.get(n, "OPEN"),
            "status": it.get("status") or "Backlog",
            "priority": it.get("priority") or "P2",
            "size": it.get("size") or "",
            "work_type": it.get("work type") or "",
            "area": it.get("area") or "",
            "milestone": (it.get("milestone") or {}).get("title", ""),
            "deps": depends_on(c.get("body", "")),
        })
    for i in items:
        i["open_deps"] = [d for d in i["deps"] if states.get(d) == "OPEN"]
    return items


def depends_on(body):
    m = re.search(r"^## Depends on\s*\n(.*?)(?=^## |\Z)", body or "", re.S | re.M)
    return [int(x) for x in re.findall(r"#(\d+)", m.group(1))] if m else []


def sort_key(i):
    return (PRIO_ORDER.get(i["priority"], 9), i["milestone"], i["number"])


def ready(items):
    return [i for i in items if i["state"] == "OPEN"
            and i["status"] in PICKABLE and not i["open_deps"]]


def pick_next(items):
    cands = ready(items)
    for status in PICKABLE:
        pool = sorted((i for i in cands if i["status"] == status), key=sort_key)
        if pool:
            return pool[0]
    return None


def line(i):
    deps = f"  waits on {', '.join('#%d' % d for d in i['open_deps'])}" if i["open_deps"] else ""
    return (f"#{i['number']:<3} {i['priority']} {i['size']:<2} {i['status']:<11} "
            f"{i['work_type']:<8} {i['area']:<10} {i['milestone']:<24} {i['title']}{deps}")


def show(i):
    print(f"#{i['number']} {i['title']}\n{i['url']}")
    print(f"Status: {i['status']} | Priority: {i['priority']} | Size: {i['size']} | "
          f"Work type: {i['work_type']} | Area: {i['area']} | Milestone: {i['milestone']}")
    if i["open_deps"]:
        print(f"Waiting on open issues: {', '.join('#%d' % d for d in i['open_deps'])}")
    print("\n" + (i["body"] or "(no description)"))


def find(items, n):
    for i in items:
        if i["number"] == n:
            return i
    sys.exit(f"#{n} is not on the board")


def set_status(item, status):
    fields = json.loads(gh("project", "field-list", PROJECT, "--owner", OWNER,
                           "--format", "json"))["fields"]
    f = next(f for f in fields if f["name"] == "Status")
    opts = {o["name"].lower(): o for o in f["options"]}
    o = opts.get(status.lower())
    if not o:
        sys.exit(f"Unknown status '{status}'. Choose one of: {', '.join(x['name'] for x in f['options'])}")
    gh("project", "item-edit", "--project-id", PROJECT_ID, "--id", item["id"],
       "--field-id", f["id"], "--single-select-option-id", o["id"])
    return o["name"]


def git(*args, check=True):
    r = subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT)
    if check and r.returncode:
        sys.exit(f"git {' '.join(args)} failed:\n{r.stderr.strip()}")
    return r.stdout.strip()


def branch_name(item):
    slug = re.sub(r"[^a-z0-9]+", "-", item["title"].lower()).strip("-")[:40].rstrip("-")
    return f"task/{item['number']}-{slug}"


def create_branch(item):
    if git("status", "--porcelain"):
        print("Working tree is not clean: commit or stash first, then run:")
        print(f"  git switch -c {branch_name(item)} origin/main")
        return
    git("fetch", "origin", check=False)
    base = "origin/main" if git("rev-parse", "--verify", "-q", "origin/main", check=False) else "main"
    name = branch_name(item)
    if git("rev-parse", "--verify", "-q", name, check=False):
        git("switch", name)
    else:
        git("switch", "-c", name, base)
    print(f"On branch {name} (from {base}).")


def claim(item):
    if item["status"] in ("In progress", "Writing up", "Review"):
        sys.exit(f"#{item['number']} is already {item['status']}. Pick another task.")
    if item["open_deps"]:
        sys.exit(f"#{item['number']} waits on open issues: {', '.join('#%d' % d for d in item['open_deps'])}")
    gh("issue", "edit", "-R", REPO, str(item["number"]), "--add-assignee", "@me")
    set_status(item, "In progress")
    print(f"Claimed #{item['number']}: moved to In progress and assigned to you.")
    create_branch(item)
    print()


def run_gate(n):
    return subprocess.run([sys.executable, str(ROOT / "scripts" / "gate.py"), "local", str(n)]).returncode == 0


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return
    cmd, rest = argv[0], argv[1:]
    items = load_items()

    if cmd == "next":
        i = pick_next(items)
        if not i:
            print("Nothing is ready to start. Run 'scripts/tasks.py list --all' to see blocked or in-progress tasks.")
            return
        if "--claim" in rest:
            claim(i)
        show(i)
    elif cmd == "list":
        pool = [i for i in items if i["state"] == "OPEN"] if "--all" in rest else ready(items)
        for i in sorted(pool, key=sort_key):
            print(line(i))
    elif cmd == "show" and rest:
        show(find(items, int(rest[0].lstrip("#"))))
    elif cmd == "claim" and rest:
        i = find(items, int(rest[0].lstrip("#")))
        claim(i)
        show(i)
    elif cmd == "gate":
        sys.exit(subprocess.run([sys.executable, str(ROOT / "scripts" / "gate.py"), "local", *rest[:1]]).returncode)
    elif cmd == "move" and len(rest) >= 2:
        i = find(items, int(rest[0].lstrip("#")))
        target = " ".join(rest[1:]).strip().lower()
        if target == "done":
            sys.exit("Refused: a task becomes Done when its PR merges with every gate green "
                     "(reviewer approval, CI, and human approval where required).")
        if target == "review" and not run_gate(i["number"]):
            sys.exit(f"Refused: #{i['number']} does not pass the local gate yet (see FAIL items above).")
        name = set_status(i, " ".join(rest[1:]))
        print(f"#{i['number']} moved to {name}.")
    else:
        print(__doc__)
        sys.exit(1)


if __name__ == "__main__":
    main(sys.argv[1:])
