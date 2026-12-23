# SPDX-License-Identifier: GPL-3.0-or-later
"""Order of events in the update job (roles/base/files/freehold-host), against a fake Podman.

The lab runs the same cases on real VMs; these are for quick feedback.
"""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parent.parent / "roles/base/files/freehold-host"
sys.dont_write_bytecode = True  # do not leave a cache next to the role's file
loader = importlib.machinery.SourceFileLoader("freehold_host", str(TOOL))
spec = importlib.util.spec_from_loader("freehold_host", loader)
host_tool = importlib.util.module_from_spec(spec)
loader.exec_module(host_tool)


class FakeHost(host_tool.Host):
    """Images are names -> IDs. self.registry holds what a pull gives."""

    def __init__(self, etc, registry, sick=(), backup_ok=True, bad_images=()):
        super().__init__(etc, self.fake_run)
        self.registry, self.sick, self.backup_ok, self.bad_images = registry, set(sick), backup_ok, bad_images
        self.running, self.images, self.log = {}, {}, []
        for s in self.services.values():
            for c in s["containers"]:
                self.running[c["name"]] = self.images[c["image"]] = "old-" + c["name"]

    def fake_run(self, args, timeout=0):
        if args[0] == "/backup":
            self.log.append(f"backup {args[1]}")
            return (0 if self.backup_ok else 1), "", "no space"
        cmd = args[next(i for i, a in enumerate(args) if a in ("podman", "systemctl")):]
        if cmd[0] == "systemctl" and "restart" in cmd:
            for unit in cmd[3:]:
                name = unit.removesuffix(".service")
                ref = next(c["image"] for s in self.services.values() for c in s["containers"] if c["name"] == name)
                self.running[name] = self.images[ref]
                self.log.append(f"restart {name}")
        elif cmd[1] == "pull":
            if cmd[3] not in self.registry:
                return 1, "", "registry down"
            self.images[cmd[3]] = self.registry[cmd[3]]
        elif cmd[1] == "tag":
            self.images[cmd[3]] = self.images.get(cmd[2], cmd[2])
        elif cmd[1] == "untag":
            self.images.pop(cmd[2], None)
        elif cmd[1:3] == ["image", "inspect"]:
            return (0, self.images[cmd[5]], "") if cmd[5] in self.images else (1, "", "")
        elif cmd[1:3] == ["container", "inspect"]:
            return 0, self.running[cmd[5]], ""
        elif cmd[1:3] == ["image", "prune"]:
            self.log.append("prune")
        return 0, "", ""

    def health(self, service, wait=0):
        bad = any(self.running[c["name"]] in self.bad_images for c in service["containers"])
        return "sick" if bad or service["name"] in self.sick else ""


def service(name, auto=True, stateless=False, containers=("app",)):
    return {"name": name, "kind": "container", "auto_update": auto, "health_check": {"exec": {}},
            "backup": {"stateless": True} if stateless else {"volumes": ["data"]},
            "containers": [{"name": f"{name}-{c}", "image": f"reg/{name}-{c}"} for c in containers]}


class UpdateTest(unittest.TestCase):
    def setUp(self):
        quiet = contextlib.redirect_stdout(io.StringIO())
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)

    def host(self, *services, registry=None, **kwargs):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        etc = Path(tmp.name)
        (etc / "services").mkdir()
        (etc / "host.json").write_text(json.dumps({"user": "u", "uid": 1, "backup_command": "/backup"}))
        for s in services:
            (etc / "services" / f"{s['name']}.json").write_text(json.dumps(s))
        if registry is None:
            registry = {c["image"]: "new-" + c["name"] for s in services for c in s["containers"]}
        return FakeHost(etc, registry, **kwargs)

    def test_update_keeps_the_old_image(self):
        h = self.host(service("a"))
        report, failed = h.update()
        self.assertEqual((report["a"]["result"], failed), ("updated", []))
        self.assertEqual(h.log, ["backup a", "restart a-app", "prune"])
        self.assertEqual(h.images["localhost/rollback/a-app:previous"], "old-a-app")
        self.assertNotIn("localhost/rollback/a-app:running", h.images)

    def test_nothing_new_keeps_the_older_previous(self):
        h = self.host(service("a"), registry={"reg/a-app": "old-a-app"})
        h.images["localhost/rollback/a-app:previous"] = "older"
        self.assertEqual(h.update()[0]["a"]["result"], "up to date")
        self.assertEqual(h.images["localhost/rollback/a-app:previous"], "older")

    def test_failed_backup_stops_every_update(self):
        h = self.host(service("a"), service("b", stateless=True), backup_ok=False)
        report, failed = h.update()
        self.assertEqual((report["a"]["result"], report["b"]["result"]), ("backup failed", "not updated"))
        self.assertEqual((h.log, failed), (["backup a"], ["a"]))

    def test_unhealthy_stack_is_skipped_and_others_continue(self):
        h = self.host(service("a"), service("b"), sick=["a"])
        h.images["localhost/rollback/a-app:previous"] = "last-good"
        report, failed = h.update()
        self.assertEqual((report["a"]["result"], report["b"]["result"], failed), ("skipped", "updated", ["a"]))
        self.assertEqual(h.images["localhost/rollback/a-app:previous"], "last-good")
        self.assertNotIn("prune", h.log)

    def test_faulty_image_never_replaces_the_last_good_one(self):
        h = self.host(service("a"), bad_images=["new-a-app", "newer"])
        self.assertEqual(h.update()[0]["a"]["result"], "update failed")
        h.registry["reg/a-app"] = "newer"
        self.assertEqual(h.update()[0]["a"]["result"], "skipped")
        self.assertEqual(h.images["localhost/rollback/a-app:previous"], "old-a-app")

    def test_interrupted_run_is_finished(self):
        h = self.host(service("a"))
        h.images["localhost/rollback/a-app:running"] = "old-a-app"
        h.running["a-app"] = h.images["reg/a-app"] = "new-a-app"
        self.assertEqual(h.update()[0]["a"]["result"], "up to date")
        self.assertEqual(h.images["localhost/rollback/a-app:previous"], "old-a-app")

    def test_half_pulled_stack_remembers_the_old_image(self):
        h = self.host(service("a", containers=("db", "app")), registry={"reg/a-db": "new-a-db"})
        self.assertEqual(h.update()[0]["a"]["result"], "update failed")
        h.running["a-db"] = "new-a-db"  # a reboot starts what the name now points at
        h.registry["reg/a-app"] = "old-a-app"
        h.update()
        self.assertEqual(h.images["localhost/rollback/a-db:previous"], "old-a-db")

    def test_auto_update_without_backup_or_health_check_is_refused(self):
        for field in ("backup", "health_check"):
            with self.subTest(field):
                s = service("a")
                s[field] = None
                h = self.host(s)
                self.assertEqual(h.update()[1], ["a"])
                self.assertEqual(h.log, [])

    def test_manual_stack_is_left_alone(self):
        h = self.host(service("a", auto=False), service("b", stateless=True))
        self.assertEqual(h.update()[0]["a"]["result"], "not updated automatically")
        self.assertEqual(h.running["a-app"], "old-a-app")


if __name__ == "__main__":
    unittest.main()
