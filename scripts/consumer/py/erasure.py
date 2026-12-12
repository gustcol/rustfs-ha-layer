"""Measure how long object bytes stay on the data volumes after DeleteObject or an overwrite.

The tool container has the data volumes mounted read-only under /vols/<n>. A unique marker is
repeated through each object, and every poll scans all volumes for it (including .rustfs.sys).

  erasure.py dist  [--spacing S] [--reps N] [--timeout T]   delete and overwrite distribution
  erasure.py put   KEY SIZE MARKER                            write an object (no waiting)
  erasure.py over  KEY SIZE MARKER                            overwrite with other content
  erasure.py del   KEY                                        delete
  erasure.py wait  MARKER [--timeout T]                       poll until the marker is gone
  erasure.py scan  MARKER                                     count files that contain it

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV (S3_ACCESS_KEY, S3_SECRET_KEY lines), optional S3_CA_FILE,
VOLS (default /vols). Keys start with nt-ci-erasure-.
"""
from __future__ import annotations

import argparse
import os
import secrets
import sys
import threading
import time

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

VOLS = os.environ.get("VOLS", "/vols")


def client() -> Client:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    return Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""))


def body(size: int, marker: str) -> bytes:
    unit = (marker + "\n").encode()
    return (unit * (size // len(unit) + 1))[:size]


def scan(marker: str) -> list[str]:
    needle = marker.encode()
    hits: list[str] = []
    for root, _dirs, files in os.walk(VOLS):
        for f in files:
            p = os.path.join(root, f)
            try:
                with open(p, "rb") as fh:
                    while True:
                        chunk = fh.read(8 * 1024 * 1024)
                        if not chunk:
                            break
                        if needle in chunk:
                            hits.append(p[len(VOLS) + 1 :])
                            break
            except OSError:
                continue
    return hits


def wait_gone(marker: str, timeout: float, t0: float) -> float | None:
    while True:
        if not scan(marker):
            return time.monotonic() - t0
        if time.monotonic() - t0 > timeout:
            return None
        time.sleep(1)


def mk_marker() -> str:
    return "MK" + secrets.token_hex(12)


def put(c: Client, key: str, data: bytes) -> None:
    r = c.request("PUT", f"/{os.environ['S3_BUCKET']}/{key}", body=data)
    if r.status != 200:
        raise SystemExit(f"PUT {key} -> {r.status} {r.error_code()}")


def dist(args: argparse.Namespace) -> int:
    c = client()
    bucket = os.environ["S3_BUCKET"]
    cases = [("delete-inline-2KB", 2048, "delete"), ("delete-300KB", 300 * 1024, "delete"), ("delete-3MB", 3 * 1024 * 1024, "delete"),
             ("overwrite-inline-2KB", 2048, "over"), ("overwrite-3MB", 3 * 1024 * 1024, "over")]
    results: dict[str, list[tuple[str, float | None]]] = {n: [] for n, _s, _m in cases}
    lock = threading.Lock()
    threads: list[threading.Thread] = []

    def one(name: str, size: int, mode: str, i: int) -> None:
        key = f"nt-ci-erasure-{name}-{i}-{secrets.token_hex(3)}"
        old = mk_marker()
        put(c, key, body(size, old))
        present = len(scan(old))
        if mode == "delete":
            r = c.request("DELETE", f"/{bucket}/{key}")
        else:
            put(c, key, body(size, mk_marker()))
            r = None
        t0 = time.monotonic()
        t = wait_gone(old, args.timeout, t0)
        if r is not None and r.status not in (200, 204):
            t = None
        with lock:
            results[name].append((f"present_before={present}", t))
        c.request("DELETE", f"/{bucket}/{key}")

    for i in range(args.reps):
        for name, size, mode in cases:
            th = threading.Thread(target=one, args=(name, size, mode, i))
            th.start()
            threads.append(th)
        time.sleep(args.spacing)
    for th in threads:
        th.join()
    for name, _s, _m in cases:
        vals = sorted(v for _p, v in results[name] if v is not None)
        lost = sum(1 for _p, v in results[name] if v is None)
        pre = {p for p, _v in results[name]}
        if vals:
            print(f"{name}: n={len(results[name])} not_gone={lost} min={vals[0]:.1f}s median={vals[len(vals)//2]:.1f}s max={vals[-1]:.1f}s {sorted(pre)} all={[round(v) for v in vals]}")
        else:
            print(f"{name}: n={len(results[name])} not_gone={lost} {sorted(pre)}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["dist", "put", "over", "del", "wait", "scan"])
    ap.add_argument("rest", nargs="*")
    ap.add_argument("--spacing", type=float, default=25)
    ap.add_argument("--reps", type=int, default=12)
    ap.add_argument("--timeout", type=float, default=420)
    a = ap.parse_args()
    bucket = os.environ.get("S3_BUCKET", "")
    if a.cmd == "dist":
        return dist(a)
    if a.cmd in ("put", "over"):
        key, size, marker = a.rest[0], int(a.rest[1]), a.rest[2]
        c = client()
        put(c, key, body(size, marker))
        print(f"{a.cmd} {key} present_in={len(scan(marker))} files")
    elif a.cmd == "del":
        r = client().request("DELETE", f"/{bucket}/{a.rest[0]}")
        print("delete", r.status)
    elif a.cmd == "wait":
        t = wait_gone(a.rest[0], a.timeout, time.monotonic())
        print("gone after", "NOT GONE" if t is None else f"{t:.1f}s")
    elif a.cmd == "scan":
        print(scan(a.rest[0]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
