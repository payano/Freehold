# SPDX-License-Identifier: GPL-3.0-or-later
"""Rules of tools/freehold_state.py. Run: python -m unittest discover -s tests (in ansible/)."""
import contextlib
import copy
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ANSIBLE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ANSIBLE / "tools"))
import freehold_state  # noqa: E402

DEFINITION = {
    "name": "app", "title": "Test app", "kind": "container", "version": "1", "supported_versions": ["1", "2"],
    "auto_update": True,
    "settings": {"level": {"type": "string", "description": "Log level", "enum": ["info", "debug"], "default": "info"},
                 "text": {"type": "string", "description": "Free text", "default": "x"}},
    "secrets": {"db-password": "Database password"},
    "containers": {
        "web": {"image": "docker.io/example/web:{version}", "env": {"LEVEL": "{setting.level}", "TEXT": "{setting.text}"}},
        "db": {"image": "docker.io/example/db:9", "secrets": ["db-password"], "volumes": {"db": "/data"}}},
    "health_check": {"http": {"container": "web", "port": 80, "path": "/"}},
    "backup": {"dumps": [{"container": "db", "command": ["dump"], "covers": "db"}]},
}
STATE = {"customer": "acme", "domain": "acme.test", "services": {
    "app": {"enabled": True, "hosts": ["h1"], "secrets": {"db-password": "app-database"}}}}
SECRETS = {"app-database": "ENC[AES256_GCM,data:x]", "sops": {"version": "3"}}


class StateTest(unittest.TestCase):
    def setUp(self):
        self.d, self.s, self.x = copy.deepcopy(DEFINITION), copy.deepcopy(STATE), copy.deepcopy(SECRETS)

    def resolve(self, raw_state=None, hosts="h1,h2"):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "services").mkdir()
            (tmp / "services/app.yml").write_text(yaml.safe_dump(self.d, sort_keys=False))
            (tmp / "state.yml").write_text(raw_state or yaml.safe_dump(self.s))
            (tmp / "secrets.yml").write_text(yaml.safe_dump(self.x))
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = freehold_state.main(["resolve", "--services", str(tmp / "services"), "--state", str(tmp / "state.yml"),
                                          "--secrets", str(tmp / "secrets.yml"), "--customer", "acme", "--hosts", hosts])
            return rc, json.loads(out.getvalue()) if rc == 0 else err.getvalue()

    def app(self):
        rc, result = self.resolve()
        self.assertEqual(rc, 0, result)
        return result["hosts"]["h1"][0]

    def refused(self, text, **kwargs):
        rc, err = self.resolve(**kwargs)
        self.assertEqual(rc, 1)
        self.assertIn(text, err)

    def test_valid_state(self):
        app = self.app()
        self.assertTrue(app["auto_update"])
        self.assertEqual(app["containers"][0]["image"], "docker.io/example/web:1")
        self.assertEqual(app["containers"][0]["env"]["LEVEL"], "info")
        self.assertEqual(app["secrets"], {"app-db-password": "app-database"})

    def test_auto_update_needs_backup_and_health_check(self):
        for field in ("backup", "health_check"):
            with self.subTest(field):
                self.setUp()
                del self.d[field]
                self.refused(f"'{field}' is a required property")

    def test_tokens_that_cannot_be_resolved(self):
        self.d["containers"]["web"]["env"]["TEXT"] = "{text}"
        self.refused("unknown token '{text}'")
        self.setUp()
        self.d["containers"]["web"]["image"] = "docker.io/example/web:{fqdn}"
        self.refused("only {version} can be used in 'image'")

    def test_every_volume_needs_a_backup(self):
        self.d["backup"] = {"stateless": True}
        self.refused("volume 'db' is not covered by 'backup'")

    def test_customer_cannot_force_auto_update(self):
        self.d["auto_update"] = False
        self.s["services"]["app"]["auto_update"] = True
        self.refused("does not allow automatic updates")

    def test_customer_can_pause_auto_update(self):
        self.s["services"]["app"]["auto_update"] = False
        self.assertFalse(self.app()["auto_update"])

    def test_rollback_uses_previous_and_pauses_updates(self):
        self.s["services"]["app"]["rollback"] = ["db"]
        app = self.app()
        self.assertFalse(app["auto_update"])
        self.assertEqual([c["rolled_back"] for c in app["containers"]], [False, True])
        self.assertEqual([c["image"] for c in app["containers"]],
                         ["docker.io/example/web:1", "docker.io/example/db:9"])

    def test_version_must_be_reviewed(self):
        self.s["services"]["app"]["version"] = "3"
        self.refused("version '3' is not one of")

    def test_settings(self):
        self.s["services"]["app"]["settings"] = {"level": "loud"}
        self.refused("'loud' is not one of")
        self.s["services"]["app"]["settings"] = {"other": 1}
        self.refused("'other' was unexpected")
        self.s["services"]["app"]["settings"] = {"text": "a\nEVIL=1"}
        self.refused("line break")

    def test_a_service_that_is_off_is_checked_too(self):
        self.s["services"]["app"] = {"enabled": False, "settings": {"level": "loud"}}
        self.refused("'loud' is not one of")

    def test_secrets_are_references(self):
        self.s["services"]["app"]["secrets"] = {"db-password": "missing-name"}
        self.refused("secret 'missing-name' is not in the customer's secrets file")
        self.s["services"]["app"]["secrets"] = {}
        self.refused("needs a secret for 'db-password'")

    def test_secrets_file_must_be_encrypted(self):
        del self.x["sops"]
        self.refused("is not encrypted with SOPS")
        self.x = {"app-database": "plain", "sops": {}}
        self.refused("'app-database' is not an encrypted string")

    def test_secret_cannot_be_a_setting(self):
        self.d["settings"]["smtp_password"] = {"type": "string", "description": "x", "default": ""}
        self.refused("looks like a secret")

    def test_placement(self):
        self.s["services"]["app"]["hosts"] = ["other-customers-host"]
        self.refused("is not in group customer_acme")
        self.s["services"]["app"]["hosts"] = ["h1", "h2"]
        self.refused("can only run on one host")

    def test_customer_must_match_the_group(self):
        self.s["customer"] = "other"
        self.refused("inventory group is 'customer_acme'")

    def test_unknown_service_and_duplicate_key(self):
        self.s["services"]["nope"] = {"enabled": True}
        self.refused("no such service definition")
        self.refused("duplicate key 'customer'", raw_state="customer: a\ncustomer: b\n")

    def test_route_needs_the_proxy(self):
        self.d["route"] = {"container": "web", "port": 80}
        self.refused("runs routed services but not the proxy")

    def test_shipped_definitions(self):
        problems = freehold_state.Problems()
        freehold_state.load_services([ANSIBLE / "services"], problems)
        self.assertEqual(problems, [])

    def native(self, **changes):
        self.d = {"name": "app", "title": "Native", "kind": "native", "version": "debian-13", "required": False, "role": "app",
                  "packages": ["app"], "secrets": {"db-password": "Password"},
                  "settings": {"networks": {"type": "string", "description": "Networks", "default": "10.0.0.0/8, fd00::/8"}},
                  "ports": [{"port": 6000, "to": 6009, "protocol": "tcp", "from": "networks"}],
                  "health_check": {"unit": "app.service"}, "backup": {"stateless": True}, **changes}

    def test_native_secrets_and_port_sources(self):
        self.native()
        app = self.app()
        self.assertEqual(app["secrets"], {"db-password": "app-database"})
        self.assertEqual(app["ports"], [{"port": 6000, "to": 6009, "protocol": "tcp", "sources": [
            {"family": "ip", "net": "10.0.0.0/8"}, {"family": "ip6", "net": "fd00::/8"}]}])

    def test_native_secret_must_exist_and_be_used(self):
        self.native()
        self.s["services"]["app"]["secrets"] = {}
        self.refused("needs a secret for 'db-password'")
        self.native(role="app")
        del self.d["role"]
        self.refused("'secrets' needs an optional component with a role")

    def test_bad_networks_are_refused(self):
        self.native()
        for text in ("10.0.0.1/8", "office", ""):
            self.s["services"]["app"]["settings"] = {"networks": text}
            self.refused("setting 'networks'")

    def test_the_internet_is_not_a_network_of_the_customer(self):
        self.native()
        for text in ("0.0.0.0/0", "0.0.0.0/1,128.0.0.0/1", "10.0.0.0/8, ::/0", "8.0.0.0/8", "2000::/3", "10.0.0.0/7"):
            self.s["services"]["app"]["settings"] = {"networks": text}
            self.refused("too much of the internet")
        for text in ("100.64.0.0/10", "192.0.2.0/24", "203.0.0.0/16", "2001:db8::/32", "fd00::/8"):
            self.s["services"]["app"]["settings"] = {"networks": text}
            self.app()

    def test_bad_port_ranges_are_refused(self):
        self.native(ports=[{"port": 6009, "to": 6000, "protocol": "tcp"}])
        self.refused("ends before it starts")
        self.native(ports=[{"port": 6000, "protocol": "tcp", "from": "nets"}])
        self.refused("'from' must name a text setting")
        self.native(ports=[{"port": 6000, "to": 6009, "protocol": "tcp"}, {"port": 6005, "protocol": "tcp"}])
        self.refused("port 6005/tcp is used by several services")


if __name__ == "__main__":
    unittest.main()
