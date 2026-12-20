#!/usr/bin/env python3
"""Validate Freehold write-ups in docs/{spikes,decisions,builds}/NNN-name.md.

Usage:
  scripts/check_docs.py              Check every write-up in docs/
  scripts/check_docs.py FILE...      Check the given files

A write-up fails when a required section is missing or too thin, when it holds
placeholders (TODO, TBD, FIXME, XXX, template comments only), when it lists fewer
than two alternatives, when Evidence has no code block or link, or when an
acceptance criterion is unticked or has no evidence next to it.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SPEC = {
    "spikes": {
        "sections": ["Question", "Context", "Alternatives considered", "Setup", "Findings",
                     "Evidence", "Recommendation", "Long-term consequences",
                     "Acceptance criteria", "Open questions"],
        "alternatives": "Alternatives considered",
    },
    "decisions": {
        "sections": ["Context", "Options considered", "Decision", "Rationale",
                     "Long-term consequences", "Evidence", "Acceptance criteria", "Revisit when"],
        "alternatives": "Options considered",
    },
    "builds": {
        "sections": ["Summary", "Design and alternatives", "How to run", "Verification",
                     "Evidence", "Long-term maintenance", "Security", "Acceptance criteria",
                     "Known limitations"],
        "alternatives": "Design and alternatives",
    },
}
MIN_CHARS = 80
MIN_CHARS_FOR = {
    "Open questions": 4, "Known limitations": 4, "Revisit when": 30, "Decision": 40,
    "Long-term consequences": 200, "Long-term maintenance": 200,
}
NAME_RE = re.compile(r"^(\d{3})-[a-z0-9][a-z0-9-]*\.md$")
PLACEHOLDER_RE = re.compile(r"\b(TODO|TBD|FIXME|XXX)\b|lorem ipsum|<Short title>|Issue: #N\b")
CRITERION_RE = re.compile(r"^\s*[-*] \[([ xX])\] (.+)$", re.M)
EVIDENCE_SPLIT_RE = re.compile(r"\s(?:—|--)\s")


def strip_comments(text):
    return re.sub(r"<!--.*?-->", "", text, flags=re.S)


def sections(text):
    out, current = {}, None
    for line in text.splitlines():
        m = re.match(r"^## (.+?)\s*$", line)
        if m:
            current = m.group(1)
            out[current] = ""
        elif current:
            out[current] += line + "\n"
    return out


def count_alternatives(body):
    subs = len(re.findall(r"^### \S", body, re.M))
    bullets = len(re.findall(r"^[-*] \S", body, re.M))
    return max(subs, bullets)


def check_file(path):
    """Return (errors, info). info['criteria'] is the number of ticked criteria with evidence."""
    path = Path(path)
    errors, info = [], {"criteria": 0, "type": path.parent.name}
    m = NAME_RE.match(path.name)
    if not m:
        return [f"file name must be NNN-short-name.md (lowercase), got {path.name}"], info
    kind = path.parent.name
    if kind not in SPEC:
        return [f"write-ups live in docs/spikes, docs/decisions or docs/builds, not {path.parent}"], info
    number = int(m.group(1))
    text = strip_comments(path.read_text(encoding="utf-8"))
    spec = SPEC[kind]

    im = re.search(r"^Issue: #(\d+)\s*$", text, re.M)
    if not im:
        errors.append("missing 'Issue: #N' line")
    elif int(im.group(1)) != number:
        errors.append(f"'Issue: #{im.group(1)}' does not match the file number {number:03d}")
    if kind == "decisions" and not re.search(r"^Status: (Proposed|Accepted|Superseded)\b", text, re.M):
        errors.append("missing 'Status: Proposed|Accepted|Superseded' line")
    if not re.search(r"^# \S", text, re.M):
        errors.append("missing '# Title' heading")

    for hit in sorted(set(x.group(0) for x in PLACEHOLDER_RE.finditer(text))):
        errors.append(f"placeholder left in text: '{hit}'")

    secs = sections(text)
    for name in spec["sections"]:
        if name not in secs:
            errors.append(f"missing section '## {name}'")
            continue
        body = secs[name].strip()
        need = MIN_CHARS_FOR.get(name, MIN_CHARS)
        if len(body) < need:
            errors.append(f"section '{name}' is too thin ({len(body)} chars, needs at least {need})")

    alt = secs.get(spec["alternatives"], "")
    if spec["alternatives"] in secs and count_alternatives(alt) < 2:
        errors.append(f"'{spec['alternatives']}' must describe at least two real alternatives "
                      "(### subsections or bullet points)")

    ev = secs.get("Evidence", "")
    if "Evidence" in secs and not re.search(r"```|https?://|\]\(", ev):
        errors.append("'Evidence' needs at least one code block or link")

    crit = secs.get("Acceptance criteria", "")
    items = CRITERION_RE.findall(crit)
    if "Acceptance criteria" in secs and not items:
        errors.append("'Acceptance criteria' must list every criterion as '- [x] criterion — evidence: ...'")
    good = 0
    for mark, rest in items:
        short = rest[:60]
        if mark == " ":
            errors.append(f"criterion not met (unticked): '{short}'")
            continue
        parts = EVIDENCE_SPLIT_RE.split(rest, maxsplit=1)
        if len(parts) < 2 or len(parts[1].strip()) < 15:
            errors.append(f"criterion has no evidence after ' — ': '{short}'")
            continue
        good += 1
    info["criteria"] = good
    return errors, info


def all_docs():
    return sorted(p for kind in SPEC for p in (ROOT / "docs" / kind).glob("*.md")
                  if p.name != "TEMPLATE.md")


def main(argv):
    if argv and argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    files = [Path(a) for a in argv] if argv else all_docs()
    failed = 0
    for f in files:
        errors, _ = check_file(f)
        rel = f.resolve().relative_to(ROOT) if f.resolve().is_relative_to(ROOT) else f
        if errors:
            failed += 1
            print(f"FAIL {rel}")
            for e in errors:
                print(f"     - {e}")
        else:
            print(f"ok   {rel}")
    if not files:
        print("No write-ups yet.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
