#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Validate service definitions and a customer's desired state, and resolve them.

  freehold_state.py services --services DIR...
        Check every definition.
  freehold_state.py resolve --services DIR... --state FILE --secrets FILE --customer NAME --hosts A,B
        Check one customer and print, as JSON, exactly what each host must run.

The playbooks and an admin interface use this same tool, so there is one set of
rules. It never decrypts anything: SOPS leaves key names readable, and names are
all that is needed to check that a secret exists. Every problem is reported at
once on stderr, with exit code 1.
"""
import argparse
import ipaddress
import json
import re
import sys
from pathlib import Path

import yaml
from jsonschema import Draft202012Validator
from jsonschema.exceptions import SchemaError

SCHEMAS = Path(__file__).resolve().parent.parent / "schemas"
TOKEN_RE = re.compile(r"\{([a-z0-9_.]+)\}")
SECRET_NAME_RE = re.compile(r"(password|passwd|secret|token|credential|private_key|api_key)")


# Where a port with 'from' may be opened to: private and VPN ranges of any size, public
# networks only as large as one organisation can own (/16, or /32 for IPv6).
PRIVATE = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "fc00::/7")]


class UniqueKeyLoader(yaml.SafeLoader):
    """Plain YAML would silently keep the last of two identical keys."""


def _unique_mapping(loader, node, deep=False):
    seen = set()
    for key_node, _ in node.value:
        key = loader.construct_object(key_node, deep=True)
        if key in seen:
            raise yaml.constructor.ConstructorError(None, None, f"duplicate key '{key}'", key_node.start_mark)
        seen.add(key)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)


UniqueKeyLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _unique_mapping)


class Problems(list):
    def add(self, where, message):
        self.append(f"{where}: {message}")

    def schema(self, where, validator, data):
        found = sorted(validator.iter_errors(data), key=lambda e: list(map(str, e.absolute_path)))
        for err in found:
            path = ".".join(map(str, err.absolute_path))
            self.add(f"{where}{': ' + path if path else ''}", err.message)
        return not found


def load_yaml(path, problems):
    try:
        data = yaml.load(Path(path).read_text(encoding="utf-8"), Loader=UniqueKeyLoader)  # noqa: S506 (a SafeLoader)
    except (OSError, yaml.YAMLError) as err:
        problems.add(path, " ".join(str(err).split()))
        return None
    if not isinstance(data, dict):
        problems.add(path, "must be a mapping")
        return None
    return data


def validator_for(name):
    return Draft202012Validator(json.loads((SCHEMAS / name).read_text(encoding="utf-8")))


def settings_schema(definition):
    return {"type": "object", "additionalProperties": False, "properties": definition["settings"],
            "required": [k for k, v in definition["settings"].items() if "default" not in v]}


def check_definition(where, d, problems):
    """Rules that JSON Schema cannot express."""
    for key, spec in d["settings"].items():
        if SECRET_NAME_RE.search(key):
            problems.add(where, f"setting '{key}' looks like a secret; declare it under 'secrets'")
        try:
            Draft202012Validator.check_schema(spec)
        except SchemaError as err:
            problems.add(where, f"setting '{key}' is not valid JSON Schema: {err.message}")
            continue
        if "default" in spec:
            problems.schema(f"{where}: default of '{key}'", Draft202012Validator(spec), spec["default"])
    for p in d.get("ports", []):
        if p.get("to", p["port"]) < p["port"]:
            problems.add(where, f"port range {p['port']}-{p['to']} ends before it starts")
        if "from" in p and d["settings"].get(p["from"], {}).get("type") != "string":
            problems.add(where, f"port {p['port']}: 'from' must name a text setting")
    if d["kind"] == "native":
        if d.get("secrets") and (d["required"] or "role" not in d):
            problems.add(where, "'secrets' needs an optional component with a role that uses them")
        return
    containers, backup = d["containers"], d["backup"]
    if d["version"] not in d["supported_versions"]:
        problems.add(where, "'version' must be one of 'supported_versions'")

    def known(name, what):
        if name not in containers:
            problems.add(where, f"{what} names unknown container '{name}'")

    known(next(iter(d["health_check"].values()))["container"], "health_check")
    if "route" in d:
        known(d["route"]["container"], "route")
    for dump in backup.get("dumps", []):
        known(dump["container"], "backup")
    declared, used = set(d.get("secrets", {})), set()
    for name, c in containers.items():
        for dep in c.get("depends_on", []):
            known(dep, f"container '{name}' depends_on")
        used |= set(c.get("secrets", []))
        if re.search(r"[{}]", c["image"].replace("{version}", "")):
            problems.add(where, f"container '{name}': only {{version}} can be used in 'image'")
        allowed = {"version", "domain", "fqdn"} | {f"setting.{key}" for key in d["settings"]}
        for value in c.get("env", {}).values():
            for token in TOKEN_RE.findall(value):
                if token not in allowed:
                    problems.add(where, f"container '{name}' uses unknown token '{{{token}}}'")
    for slot in sorted(declared ^ used):
        problems.add(where, f"secret '{slot}' must be both declared and used by a container")
    volumes = {v for c in containers.values() for v in c.get("volumes", {})}
    covered = set(backup.get("volumes", [])) | {x["covers"] for x in backup.get("dumps", [])}
    for vol in sorted(volumes - covered):
        problems.add(where, f"volume '{vol}' is not covered by 'backup'")
    for vol in sorted(covered - volumes):
        problems.add(where, f"backup names unknown volume '{vol}'")
    if d.get("socket_activated") and not any("redirect_to" in p for p in d.get("ports", [])):
        problems.add(where, "'socket_activated' needs ports with 'redirect_to'")


def load_services(dirs, problems):
    validator, services = validator_for("service.schema.json"), {}
    for directory in dirs:
        files = sorted(Path(directory).glob("*.yml"))
        if not files:
            problems.add(directory, "no service definitions found")
        for path in files:
            d = load_yaml(path, problems)
            if d is None:
                continue
            if not problems.schema(path.name, validator, d):
                continue
            if d["name"] != path.stem:
                problems.add(path.name, f"'name' is '{d['name']}' but the file is called '{path.stem}'")
            if d["name"] in services:
                problems.add(path.name, "defined twice")
            check_definition(path.name, d, problems)
            services[d["name"]] = d
    return services


def secret_names(path, problems):
    """Names in a SOPS file. Refuses a file that is not encrypted."""
    if not path or not Path(path).exists():
        return set()
    data = load_yaml(path, problems)
    if data is None:
        return set()
    if "sops" not in data:
        problems.add(path, "is not encrypted with SOPS; do not commit it")
        return set()
    names = {k for k in data if k != "sops"}
    for name in sorted(names):
        if not (isinstance(data[name], str) and data[name].startswith("ENC[")):
            problems.add(path, f"'{name}' is not an encrypted string")
    return names


def as_text(value):
    return str(value).lower() if isinstance(value, bool) else str(value)


def too_wide(net):
    if any(net.version == p.version and net.subnet_of(p) for p in PRIVATE):
        return False
    return net.prefixlen < (16 if net.version == 4 else 32)


def open_ports(d, settings, where, problems):
    """The definition's ports, with 'from' replaced by the networks in that setting."""
    out = []
    for p in d.get("ports", []):
        p = dict(p)
        if "from" in p:
            key, p["sources"] = p.pop("from"), []
            for text in str(settings.get(key, "")).split(","):
                try:
                    net = ipaddress.ip_network(text.strip())
                except ValueError as err:
                    problems.add(where, f"setting '{key}': {err}")
                    break
                if too_wide(net):
                    problems.add(where, f"setting '{key}': {net} is too much of the internet")
                    break
                p["sources"].append({"family": "ip" if net.version == 4 else "ip6", "net": str(net)})
        out.append(p)
    return out


def resolve_containers(d, want, version, settings, domain, where, problems):
    fqdn = f"{d['name']}.{domain}"
    tokens = {"version": version, "domain": domain, "fqdn": fqdn}
    tokens.update({f"setting.{k}": as_text(v) for k, v in settings.items()})
    routed = d.get("route", {}).get("container")
    rollback, out = want.get("rollback", []), []
    for name in rollback:
        if name not in d["containers"]:
            problems.add(where, f"rollback names unknown container '{name}'")
    for key, c in d["containers"].items():
        name = f"{d['name']}-{key}"
        env = {k: TOKEN_RE.sub(lambda m: tokens[m.group(1)], v) for k, v in c.get("env", {}).items()}
        for k, v in env.items():
            if any(ord(ch) < 32 or ord(ch) == 127 for ch in v):
                problems.add(where, f"{k} would contain a line break or control character")
        out.append({
            "name": name, "key": key,
            "image": c["image"].replace("{version}", version), "rolled_back": key in rollback,
            "command": c.get("command", []), "env": env,
            "secrets": [{"name": f"{d['name']}-{s}", "target": s} for s in c.get("secrets", [])],
            "volumes": [{"name": f"{d['name']}-{v}", "path": p} for v, p in c.get("volumes", {}).items()],
            "config_mount": c.get("config_mount", ""), "tmpfs": c.get("tmpfs", []),
            "capabilities": c.get("capabilities", []), "read_only": not c.get("writable_root", False),
            "depends_on": [f"{d['name']}-{x}" for x in c.get("depends_on", [])],
            "on_proxy_network": key == routed or bool(d.get("socket_activated")),
            "on_own_network": len(d["containers"]) > 1 or not (routed or d.get("socket_activated")),
        })
    return out, fqdn


def resolve(services, state, names, customer, hosts, problems):
    if not problems.schema("state", validator_for("customer.schema.json"), state):
        return None
    if state["customer"] != customer:
        problems.add("state", f"'customer' is '{state['customer']}' but the inventory group is 'customer_{customer}'")
    for name in state["services"]:
        if name not in services:
            problems.add(f"state: services.{name}", "no such service definition")
    result = {h: [] for h in hosts}
    for name, d in services.items():
        want, where = state["services"].get(name), f"state: services.{name}"
        required = d["kind"] == "native" and d["required"]
        if want is None:
            if not required:
                continue
            want = {"enabled": True}
        for field in ("version", "auto_update", "rollback"):
            if d["kind"] == "native" and field in want:
                problems.add(where, f"'{field}' does not apply to a native component")
        if required and not want["enabled"]:
            problems.add(where, "is part of every host and cannot be switched off")
        if required and "hosts" in want:
            problems.add(where, "runs on every host; remove 'hosts'")
        # A service that is off is checked too, so switching it on cannot surprise.
        settings = {k: v["default"] for k, v in d["settings"].items() if "default" in v} | want.get("settings", {})
        ok = problems.schema(f"{where}.settings", Draft202012Validator(settings_schema(d)), settings)
        slots, given = set(d.get("secrets", {})), want.get("secrets", {})
        for slot in sorted(slots - set(given)):
            problems.add(where, f"needs a secret for '{slot}' ({d['secrets'][slot]})")
        for slot in sorted(set(given) - slots):
            problems.add(where, f"has no secret slot '{slot}'")
        for slot, ref in given.items():
            if ref not in names:
                problems.add(where, f"secret '{ref}' is not in the customer's secrets file")
        on = hosts if required else want.get("hosts", [])
        if want["enabled"] and not on:
            problems.add(where, "needs 'hosts'")
        for host in on:
            if host not in result:
                problems.add(where, f"host '{host}' is not in group customer_{customer}")
        if len(on) > 1 and not required and not d.get("multi_host"):
            problems.add(where, "can only run on one host")
        entry = {k: d.get(k) for k in ("name", "title", "kind", "health_check", "backup")}
        entry.update(settings=settings, ports=open_ports(d, settings, where, problems) if ok else [], role=d.get("role", ""))
        if d["kind"] == "native":
            entry.update(version=d["version"], packages=d["packages"], secrets=given)
        else:
            version = want.get("version", d["version"])
            if version not in d["supported_versions"]:
                problems.add(where, f"version '{version}' is not one of {d['supported_versions']}")
            if want.get("auto_update") and not d["auto_update"]:
                problems.add(where, "the definition does not allow automatic updates")
            if not ok:
                continue
            containers, fqdn = resolve_containers(d, want, version, settings, state["domain"], where, problems)
            entry.update(version=version, containers=containers, socket_activated=d.get("socket_activated", False),
                         health_timeout=d.get("health_timeout", 60),
                         auto_update=d["auto_update"] and want.get("auto_update", True) and not want.get("rollback"),
                         secrets={f"{name}-{slot}": ref for slot, ref in given.items()})
            if "route" in d:
                entry["route"] = {"fqdn": fqdn, "upstream": f"{name}-{d['route']['container']}:{d['route']['port']}"}
        if want["enabled"]:
            for host in on:
                if host in result:
                    result[host].append(entry)
    for host, entries in result.items():
        # The proxy goes last: its routes point at services that must exist first.
        entries.sort(key=lambda e: (e["role"] == "proxy", e["name"]))
        if any("route" in e for e in entries) and not any(e["role"] == "proxy" for e in entries):
            problems.add("state", f"host '{host}' runs routed services but not the proxy")
        opened = [(n, p["protocol"]) for e in entries for p in e["ports"] for n in range(p["port"], p.get("to", p["port"]) + 1)]
        for port in sorted({p for p in opened if opened.count(p) > 1}):
            problems.add("state", f"host '{host}': port {port[0]}/{port[1]} is used by several services")
    return {"customer": customer, "domain": state["domain"], "hosts": result}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="action", required=True)
    for action in ("services", "resolve"):
        p = sub.add_parser(action)
        p.add_argument("--services", nargs="+", required=True, metavar="DIR")
    p.add_argument("--state", required=True)
    p.add_argument("--secrets")
    p.add_argument("--customer", required=True)
    p.add_argument("--hosts", required=True)
    args = parser.parse_args(argv)
    problems, result = Problems(), None
    services = load_services(args.services, problems)
    if args.action == "resolve":
        state = load_yaml(args.state, problems)
        names = secret_names(args.secrets, problems)
        if state is not None and not problems:
            result = resolve(services, state, names, args.customer, args.hosts.split(","), problems)
    if problems:
        print("\n".join(problems), file=sys.stderr)
        return 1
    print(json.dumps(result) if result else f"{len(services)} service definitions are valid")
    return 0


if __name__ == "__main__":
    sys.exit(main())
