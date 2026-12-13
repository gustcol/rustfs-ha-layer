#!/usr/bin/env python3
"""Replication lag probe: write a canary object on the primary, time how long it
takes to become readable on the standby, and report it.

It also reads the primary's own view of the target (isOnline, queue and failure
counters from replicationmetrics, PENDING/FAILED versions from replication/diff).

Output: one JSON object on stdout, or Prometheus text with --prom (suitable for
the node_exporter textfile collector). Exit status: 0 ok, 1 lag above --warn,
2 lag above --crit, canary missing after --timeout, or target offline.

Uses the credentials and endpoints of s3tool.py (TWOSITE_HOME), so run it where
that tool runs, or adapt the three Client(...) lines to your own endpoints.
"""
import argparse
import importlib.util
import json
import os
import sys
import time
import uuid


def _load_s3tool():
    # s3tool.py lives in ../scripts and is not an installed package
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "s3tool.py")
    spec = importlib.util.spec_from_file_location("s3tool", path)
    if spec is None or spec.loader is None:
        raise ImportError("cannot load " + path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["s3tool"] = mod
    spec.loader.exec_module(mod)
    return mod


t = _load_s3tool()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bucket", required=True)
    ap.add_argument("--prefix", default="_canary/")
    ap.add_argument("--warn", type=float, default=10.0, help="seconds")
    ap.add_argument("--crit", type=float, default=60.0, help="seconds")
    ap.add_argument("--timeout", type=float, default=120.0)
    ap.add_argument("--poll", type=float, default=0.05)
    ap.add_argument("--prom", action="store_true")
    ap.add_argument("--keep", type=int, default=20, help="canary versions to keep on the primary")
    a = ap.parse_args()

    ep = t.endpoints()
    src = t.Client(ep["A_ENDPOINT"], *t.creds("a-root"), ca=ep["CA"])
    dst = t.Client(ep["B_ENDPOINT"], *t.creds("b-root"), ca=ep["CA"])
    key = "%s%s" % (a.prefix, uuid.uuid4().hex[:12])
    body = ("canary %f" % time.time()).encode()
    r = t.put_object(src, a.bucket, key, body)
    out = {"canary_key": key, "put_status": r.status}
    lag = None
    if r.status < 300:
        vid = r.headers.get("x-amz-version-id")
        t0 = r.t_done
        while time.time() - t0 < a.timeout:
            h = t.head(dst, a.bucket, key, vid)
            if h.status == 200:
                lag = h.t_done - t0
                break
            time.sleep(a.poll)
    out["lag_seconds"] = lag

    # primary's view
    tg = src.request("GET", "/rustfs/admin/v3/list-remote-targets", {"bucket": a.bucket})
    try:
        targets = json.loads(tg.text())
        out["targets_online"] = [bool(x.get("isOnline")) for x in targets]
    except ValueError:
        out["targets_online"] = []
    df = src.request("POST", "/rustfs/admin/v3/replication/diff", {"bucket": a.bucket, "prefix": ""})
    try:
        d = json.loads(df.text())
        out["pending_or_failed_versions"] = len(d.get("Entries") or [])
    except ValueError:
        out["pending_or_failed_versions"] = None
    # prune old canaries on the primary (version deletes replicate, which is fine)
    try:
        vs = sorted((v for v in t.list_versions(src, a.bucket, a.prefix) if v["type"] == "Version"),
                    key=lambda v: v["LastModified"])
        for v in vs[:-a.keep]:
            src.request("DELETE", "/%s/%s" % (a.bucket, v["Key"]), {"versionId": v["VersionId"]})
    except Exception:  # noqa: BLE001
        pass

    status = 0
    if lag is None or not all(out["targets_online"] or [False]):
        status = 2
    elif lag > a.crit:
        status = 2
    elif lag > a.warn:
        status = 1
    out["status"] = status
    if a.prom:
        print("# TYPE twosite_replication_canary_lag_seconds gauge")
        print("twosite_replication_canary_lag_seconds %s" % (lag if lag is not None else "NaN"))
        print("# TYPE twosite_replication_canary_ok gauge")
        print("twosite_replication_canary_ok %d" % (1 if lag is not None else 0))
        print("# TYPE twosite_replication_targets_offline gauge")
        print("twosite_replication_targets_offline %d" % sum(1 for x in out["targets_online"] if not x))
        print("# TYPE twosite_replication_pending_versions gauge")
        print("twosite_replication_pending_versions %s" % (out["pending_or_failed_versions"] if out["pending_or_failed_versions"] is not None else "NaN"))
        print("# TYPE twosite_replication_canary_timestamp_seconds gauge")
        print("twosite_replication_canary_timestamp_seconds %d" % time.time())
    else:
        print(json.dumps(out))
    return status


if __name__ == "__main__":
    sys.exit(main())
