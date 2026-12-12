"""What still works when part of the cluster is down? One probe of each operation, through the endpoint and, when
NODES is set, directly on each listed node's /health/ready.

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV, KNOWN_KEY (an object written before the failure), NODES (optional)
"""
from __future__ import annotations

import os
import sys
import time
from collections.abc import Callable

sys.path.insert(0, "/init")
from s3admin import Client, Response  # noqa: E402


def main() -> int:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    c = Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""), timeout=20)
    b = os.environ["S3_BUCKET"]
    known = os.environ["KNOWN_KEY"]

    def t(label: str, fn: Callable[[], Response]) -> None:
        t0 = time.monotonic()
        try:
            r = fn()
            res = f"HTTP {r.status} {r.error_code()}"
        except OSError as e:
            res = type(e).__name__
        print(f"  {label}: {res} ({time.monotonic() - t0:.1f} s)")

    t("HeadBucket", lambda: c.request("HEAD", f"/{b}"))
    t("GetObject (written before)", lambda: c.request("GET", f"/{b}/{known}"))
    t("HeadObject (written before)", lambda: c.request("HEAD", f"/{b}/{known}"))
    t("ListObjectsV2", lambda: c.request("GET", f"/{b}", {"list-type": "2", "prefix": "nt-ci-", "max-keys": "5"}))
    t("PutObject (new key)", lambda: c.request("PUT", f"/{b}/nt-ci-quorum-{int(time.time())}", body=b"x" * 1000))
    t("DeleteObject (that key)", lambda: c.request("DELETE", f"/{b}/nt-ci-quorum-{int(time.time())}"))
    for n in filter(None, os.environ.get("NODES", "").split(",")):
        nc = Client(n, timeout=5)
        try:
            r = nc.request("GET", "/health/ready", anonymous=True)
            print(f"  {n} /health/ready: HTTP {r.status}")
        except OSError as e:
            print(f"  {n} /health/ready: {type(e).__name__}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
