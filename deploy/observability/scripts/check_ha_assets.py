#!/usr/bin/env python3
"""Static checks for the HA observability assets.

Run from anywhere: python3 -I scripts/check_ha_assets.py

1. Dashboard JSON is valid, uses a datasource variable everywhere, has no
   hardcoded datasource UIDs, hostnames or IP addresses, and has unique panel ids.
2. Every rustfs_* and haproxy_* metric used by the rules or the dashboard exists in
   the captured fixtures, or is on the short documented allowlist below.
3. Every alert in the rules has a unit test that expects it to fire and a runbook
   section in the README.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any

HA = Path(__file__).resolve().parent.parent
RULES = HA / "rules" / "rustfs-ha-alerts.yml"
TESTS = HA / "tests" / "ha-alerts.test.yml"
DASH = HA / "dashboards" / "rustfs-ha.json"
README = HA / "README.md"
FIXTURES = HA / "tests" / "fixtures"

# Metrics that are real but cannot appear in the demo fixtures. Each has a source.
NOT_IN_FIXTURES = {
    # KMS probe worker: crates/kms/src/probe.rs; needs a configured KMS backend.
    "rustfs_kms_probe_consecutive_failures",
}
EXTERNAL = {
    # Prometheus blackbox exporter, not shipped by RustFS or HAProxy.
    "probe_ssl_earliest_cert_expiry",
}

errors: list[str] = []


def fail(msg: str) -> None:
    errors.append(msg)


def base_name(name: str) -> str:
    for suffix in ("_bucket", "_count", "_sum"):
        if name.endswith(suffix):
            return name[: -len(suffix)]
    return name


def known_metrics() -> set[str]:
    names: set[str] = set()
    for line in (FIXTURES / "rustfs-1.0.7-metric-names.txt").read_text().splitlines():
        if line.strip():
            names.add(line.split()[0])
    for line in (FIXTURES / "haproxy-3.0-metric-names.txt").read_text().splitlines():
        if line.strip():
            names.add(line.split()[0])
    return names


# Label names and HAProxy backend or frontend names that look like metric names.
NOT_METRICS = {
    "rustfs_cluster_id",
    "rustfs_node",
    "rustfs_distributed",
    "rustfs_writer",
    "rustfs_readonly",
    "rustfs_frontend",
}


def used_metrics(text: str) -> set[str]:
    # Recording rules look like rustfs_ha:name and are not source metrics.
    found = set(re.findall(r"(?<![\w:])((?:rustfs|haproxy)_[a-z0-9_]+)(?![\w:])", text))
    return {m for m in found if not m.startswith("rustfs_ha") and m not in NOT_METRICS}


def check_metrics(label: str, text: str, known: set[str]) -> None:
    for metric in sorted(used_metrics(text)):
        if metric in NOT_IN_FIXTURES:
            continue
        if metric in known or base_name(metric) in known:
            continue
        fail(f"{label}: metric {metric} not found in fixtures")


def check_dashboard(known: set[str]) -> None:
    raw = DASH.read_text()
    try:
        dash = json.loads(raw)
    except json.JSONDecodeError as exc:
        fail(f"dashboard is not valid JSON: {exc}")
        return

    if not isinstance(dash.get("schemaVersion"), int):
        fail("dashboard has no integer schemaVersion")
    if dash.get("uid") not in (None, ""):
        fail("dashboard must not pin a uid, let Grafana assign one")

    variables = dash.get("templating", {}).get("list", [])
    ds_vars = [v for v in variables if v.get("type") == "datasource" and v.get("query") == "prometheus"]
    if not ds_vars:
        fail("no Prometheus datasource variable in templating")
    ds_var_name = ds_vars[0]["name"] if ds_vars else "DS_PROMETHEUS"
    expected_uid = "${" + ds_var_name + "}"

    ids: set[int] = set()

    def walk_datasource(where: str, ds: Any) -> None:
        if ds is None:
            return
        if not isinstance(ds, dict):
            fail(f"{where}: datasource must be an object, got {ds!r}")
            return
        if ds.get("type") == "grafana":
            return  # built-in annotations datasource
        if ds.get("uid") != expected_uid:
            fail(f"{where}: datasource uid is {ds.get('uid')!r}, expected {expected_uid}")

    for var in variables:
        if var.get("type") == "query":
            walk_datasource(f"variable {var.get('name')}", var.get("datasource"))
    for ann in dash.get("annotations", {}).get("list", []):
        walk_datasource(f"annotation {ann.get('name')}", ann.get("datasource"))

    exprs: list[str] = []
    for var in variables:
        if var.get("type") == "query":
            exprs.append(str(var.get("definition", "")))
    for panel in dash.get("panels", []):
        pid = panel.get("id")
        if pid in ids:
            fail(f"duplicate panel id {pid}")
        ids.add(pid)
        if panel.get("type") == "row":
            continue
        grid = panel.get("gridPos", {})
        if grid.get("x", 0) + grid.get("w", 0) > 24:
            fail(f"panel {pid} '{panel.get('title')}' overflows the 24 column grid")
        if panel.get("type") == "text":
            continue
        walk_datasource(f"panel {pid}", panel.get("datasource"))
        for target in panel.get("targets", []):
            walk_datasource(f"panel {pid} target {target.get('refId')}", target.get("datasource"))
            exprs.append(target.get("expr", ""))

    # Hardcoded hosts, IPs and personal paths anywhere in the JSON.
    if re.search(r"\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b", raw):
        fail("dashboard contains an IP address")
    if re.search(r"https?://", raw):
        fail("dashboard contains a URL")
    if "/Users/" in raw or "/home/" in raw:
        fail("dashboard contains a local path")

    check_metrics("dashboard", "\n".join(exprs), known | EXTERNAL)


def check_alert_coverage() -> None:
    rules_text = RULES.read_text()
    tests_text = TESTS.read_text()
    readme = README.read_text() if README.exists() else ""
    headings = {re.sub(r"[^a-z0-9]+", "", h.lower()) for h in re.findall(r"^#{2,4} (.+)$", readme, flags=re.M)}
    # each alert block up to the next alert or the end, with its runbook anchor
    blocks = re.split(r"^\s+- alert: ", rules_text, flags=re.M)[1:]
    if not blocks:
        fail("no alerts found in rules")
    for block in blocks:
        alert = block.split()[0]
        pattern = re.compile(r"alertname: " + alert + r"\n\s+exp_alerts:\n\s+- exp_labels:")
        if not pattern.search(tests_text):
            fail(f"alert {alert}: no unit test expects it to fire")
        anchor = re.search(r'runbook: "[^"#]*#([a-z0-9]+)"', block)
        if not anchor:
            fail(f"alert {alert}: no runbook annotation with an anchor")
        elif anchor.group(1) not in headings:
            fail(f"alert {alert}: README has no heading for anchor #{anchor.group(1)}")


def main() -> int:
    known = known_metrics()
    check_metrics("rules", RULES.read_text(), known | EXTERNAL)
    check_dashboard(known)
    check_alert_coverage()
    if errors:
        print("FAILED")
        for err in errors:
            print(f"  - {err}")
        return 1
    print(f"OK: {len(known)} known metrics, rules, dashboard and alert coverage")
    return 0


if __name__ == "__main__":
    sys.exit(main())
