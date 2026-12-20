#!/usr/bin/env python3
"""Stop hook: an agent on a task branch can't simply stop while its task fails the gate.

On a task/N-* branch, when the task's board status is "In progress" or "Writing up",
the local gate (scripts/gate.py local N) must pass. If it fails, the stop is blocked
once with the list of failing checks: finish the work, or move the task to Blocked
with a comment explaining why. A second stop attempt in a row is let through (so the
agent can ask the owner a question), with a warning shown to the owner.
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(os.environ.get("CLAUDE_PROJECT_DIR") or Path(__file__).resolve().parents[2])


def main():
    try:
        data = json.load(sys.stdin)
    except ValueError:
        data = {}
    branch = subprocess.run(["git", "rev-parse", "--abbrev-ref", "HEAD"], capture_output=True,
                            text=True, cwd=ROOT).stdout.strip()
    m = re.match(r"^task/(\d+)-", branch)
    if not m:
        return
    n = int(m.group(1))

    sys.path.insert(0, str(ROOT / "scripts"))
    try:
        import tasks
        item = next((i for i in tasks.load_items() if i["number"] == n), None)
    except SystemExit:
        item = None
    status = item["status"] if item else "unknown"
    if status not in ("In progress", "Writing up"):
        return

    r = subprocess.run([sys.executable, str(ROOT / "scripts" / "gate.py"), "local", str(n)],
                       capture_output=True, text=True, cwd=ROOT)
    if r.returncode == 0:
        print(json.dumps({"systemMessage": f"Task #{n} passes the local gate. Next: "
                                           f"scripts/tasks.py move {n} Review, then run the freehold-reviewer agent."}))
        return
    failing = "\n".join(line for line in r.stdout.splitlines() if "FAIL" in line or line.startswith("        "))
    if data.get("stop_hook_active"):
        print(json.dumps({"systemMessage": f"Warning: task #{n} stopped while it still fails the quality gate:\n{failing}"}))
        return
    print(json.dumps({"decision": "block", "reason": (
        f"Task #{n} is '{status}' and does not pass the quality gate yet:\n{failing}\n\n"
        "Do not stop with half-done work. Either finish it properly (best long-term solution, "
        "evidence for every acceptance criterion, write-up in docs/), or, if you are genuinely "
        f"blocked, comment on issue #{n} explaining why and run 'scripts/tasks.py move {n} Blocked'. "
        "If you need the owner's input, say exactly what you need.")}))


if __name__ == "__main__":
    main()
