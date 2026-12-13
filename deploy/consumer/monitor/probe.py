"""Probe for what RustFS 1.0.7 does not export: readiness, a write/read canary with latencies, free space of the
data volumes, and leftovers (open multipart uploads, trash). Prints Prometheus text, once or on a small HTTP server.

  probe.py --once
  probe.py --serve 9100 [--interval 15]

Environment:
  PROBE_TARGETS   comma list of base URLs to check for /health/ready (default http://rustfs:9000)
  S3_ENDPOINT, S3_BUCKET, APP_ENV, S3_CA_FILE    canary as the restricted user (optional; skipped if APP_ENV is unset)
  VOLS            directory with the data volumes mounted read-only as <n>/ (default /vols)
  COLLECTOR_URL   Collector Prometheus endpoint; request counters are summed per outcome (optional). The raw series
                  (rustfs_s3_http_requests_total, ...) are on the Collector itself
The canary object key is nt-ci-mon-canary and is deleted again. Needs only the standard library.
"""
from __future__ import annotations

import argparse
import http.server
import os
import re
import sys
import threading
import time
from urllib.parse import urlsplit

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

VOLS = os.environ.get("VOLS", "/vols")


def tree(path: str) -> tuple[int, int]:
    n = size = 0
    for root, _d, files in os.walk(path):
        for f in files:
            try:
                size += os.path.getsize(os.path.join(root, f))
                n += 1
            except OSError:
                pass
    return n, size


def collect() -> list[str]:
    out: list[str] = []

    def m(name: str, labels: str, value: float) -> None:
        out.append(f"{name}{{{labels}}} {value}")

    for target in os.environ.get("PROBE_TARGETS", "http://rustfs:9000").split(","):
        u = urlsplit(target)
        c = Client(target, ca_file=os.environ.get("S3_CA_FILE", ""), timeout=5)
        t0 = time.monotonic()
        try:
            st = c.request("GET", "/health/ready", anonymous=True).status
        except OSError:
            st = 0
        m("rustfs_probe_ready_http_status", f'target="{u.hostname}"', st)
        m("rustfs_probe_ready_seconds", f'target="{u.hostname}"', time.monotonic() - t0)
    if os.environ.get("APP_ENV"):
        env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
        c = Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""), timeout=10)
        key = f"/{os.environ['S3_BUCKET']}/nt-ci-mon-canary"
        body = b"c" * 4096
        for op, fn in (("put", lambda: c.request("PUT", key, body=body)), ("get", lambda: c.request("GET", key)), ("delete", lambda: c.request("DELETE", key))):
            t0 = time.monotonic()
            try:
                st = fn().status
            except OSError:
                st = 0
            m("rustfs_probe_canary_seconds", f'op="{op}"', time.monotonic() - t0)
            m("rustfs_probe_canary_success", f'op="{op}"', 1 if st in (200, 204) else 0)
    if os.path.isdir(VOLS):
        for d in sorted(os.listdir(VOLS)):
            p = os.path.join(VOLS, d)
            # Two layouts. Production mounts only two subdirectories of the data volume read-only
            # (<n>/multipart and <n>/tmp), so the probe cannot read IAM records or object data.
            # Test tools may mount a whole volume (<n>/.rustfs.sys/...). Either way statvfs on the
            # directory reports the filesystem of the data volume.
            mp = next((c for c in (os.path.join(p, ".rustfs.sys", "multipart"), os.path.join(p, "multipart")) if os.path.isdir(c)), "")
            tp = next((c for c in (os.path.join(p, ".rustfs.sys", "tmp"), os.path.join(p, "tmp")) if os.path.isdir(c)), "")
            try:
                s = os.statvfs(tp or p)
            except OSError:
                continue
            total = s.f_blocks * s.f_frsize
            free = s.f_bavail * s.f_frsize
            m("rustfs_probe_volume_total_bytes", f'volume="{d}"', total)
            m("rustfs_probe_volume_free_bytes", f'volume="{d}"', free)
            m("rustfs_probe_volume_free_ratio", f'volume="{d}"', free / total if total else 0)
            uploads = 0
            if mp:
                # layout: multipart/<hash>/<upload dir>/...  one upload dir per open multipart upload
                for h in os.listdir(mp):
                    hp = os.path.join(mp, h)
                    if os.path.isdir(hp):
                        uploads += len(os.listdir(hp))
            mf, mb = tree(mp)
            m("rustfs_probe_multipart_open_uploads", f'volume="{d}"', uploads)
            m("rustfs_probe_multipart_bytes", f'volume="{d}"', mb)
            tf, tb = tree(os.path.join(tp, ".trash"))
            m("rustfs_probe_trash_files", f'volume="{d}"', tf)
            m("rustfs_probe_trash_bytes", f'volume="{d}"', tb)
            xf, xb = tree(tp)
            m("rustfs_probe_tmp_bytes", f'volume="{d}"', xb - tb)
    if os.environ.get("COLLECTOR_URL"):
        c2 = Client(os.environ["COLLECTOR_URL"], timeout=5)
        try:
            r = c2.request("GET", "/metrics", anonymous=True)
            by_outcome: dict[str, float] = {}
            get_count = get_sum = 0.0
            for line in r.text.splitlines():
                if line.startswith("rustfs_s3_http_requests_total{"):
                    om = re.search(r'outcome="([^"]*)"', line)
                    if om:
                        by_outcome[om.group(1)] = by_outcome.get(om.group(1), 0.0) + float(line.split()[1])
                elif line.startswith("rustfs_io_get_object_request_duration_seconds_count"):
                    get_count += float(line.split()[1])
                elif line.startswith("rustfs_io_get_object_request_duration_seconds_sum"):
                    get_sum += float(line.split()[1])
            for oc, v in sorted(by_outcome.items()):
                m("rustfs_probe_s3_requests_total", f'outcome="{oc}"', v)
            m("rustfs_probe_get_duration_seconds_count", "", get_count)
            m("rustfs_probe_get_duration_seconds_sum", "", get_sum)
        except OSError:
            pass
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--serve", type=int, default=0)
    ap.add_argument("--interval", type=float, default=15)
    a = ap.parse_args()
    if a.once or not a.serve:
        print("\n".join(collect()))
        return 0
    state = {"text": ""}

    def loop() -> None:
        while True:
            state["text"] = "\n".join(collect()) + "\n"
            time.sleep(a.interval)

    threading.Thread(target=loop, daemon=True).start()

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:  # noqa: N802
            body = state["text"].encode()
            self.send_response(200 if body else 503)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args: object) -> None:  # noqa: A002
            pass

    http.server.ThreadingHTTPServer(("0.0.0.0", a.serve), H).serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
