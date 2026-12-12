"""Fill a size-capped volume through the S3 API and look at what happens.

  diskfull.py fill     write 1 MiB objects until PutObject fails, then probe more writes, reads, lists, health
  diskfull.py free N   delete the N most recent acknowledged objects, then try a write
  diskfull.py verify   read back every acknowledged object and compare the SHA-256

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV, STATE (a file that records acknowledged objects).
"""
from __future__ import annotations

import hashlib
import os
import sys
import time

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

BUCKET = os.environ["S3_BUCKET"]
STATE = os.environ["STATE"]


def client() -> Client:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    return Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""), timeout=60)


def data(key: str, size: int) -> bytes:
    return (hashlib.sha256(key.encode()).digest() * (size // 32 + 1))[:size]


def acked() -> list[tuple[str, str, int]]:
    if not os.path.exists(STATE):
        return []
    return [(p[0], p[1], int(p[2])) for p in (line.split() for line in open(STATE, encoding="utf-8")) if len(p) == 3]


def record(key: str, body: bytes) -> None:
    with open(STATE, "a", encoding="utf-8") as fh:
        fh.write(f"{key} {hashlib.sha256(body).hexdigest()} {len(body)}\n")


def put(c: Client, key: str, size: int) -> tuple[int, str]:
    body = data(key, size)
    r = c.request("PUT", f"/{BUCKET}/{key}", body=body)
    if r.status == 200:
        record(key, body)
    return r.status, r.error_code() or r.text[:120]


def health(c: Client) -> str:
    a = c.request("GET", "/health", anonymous=True)
    b = c.request("GET", "/health/ready", anonymous=True)
    return f"/health={a.status} {a.text[:100]!r}  /health/ready={b.status} {b.text[:160]!r}"


def verify(c: Client) -> int:
    bad = 0
    ents = acked()
    for key, sha, size in ents:
        r = c.request("GET", f"/{BUCKET}/{key}")
        if r.status != 200 or hashlib.sha256(r.body).hexdigest() != sha or len(r.body) != size:
            bad += 1
            print("BAD", key, r.status)
    print(f"verify: {len(ents)} acknowledged objects, bad={bad}")
    return 1 if bad else 0


def listing(c: Client) -> str:
    r = c.request("GET", f"/{BUCKET}", {"list-type": "2", "prefix": "nt-ci-full-", "max-keys": "1000"})
    return f"list HTTP {r.status}, keys={r.text.count('<Key>')}"


def main() -> int:
    c = client()
    cmd = sys.argv[1]
    if cmd == "fill":
        print("health before:", health(c))
        n = 0
        first_fail = None
        while n < 400:
            n += 1
            st, msg = put(c, f"nt-ci-full-{n:04d}", 1024 * 1024)
            if st != 200:
                first_fail = (n, st, msg)
                break
        print(f"acknowledged 1 MiB objects: {len(acked())}; first failure: {first_fail}")
        for size in (0, 1, 2048, 1024 * 1024, 5 * 1024 * 1024):
            st, msg = put(c, f"nt-ci-full-extra-{size}", size)
            print(f"  extra PutObject size={size}: HTTP {st} {msg}")
        print("health after:", health(c))
        print(listing(c))
        r = c.request("GET", f"/{BUCKET}/nt-ci-full-0001")
        print("GET first object:", r.status, len(r.body))
        return verify(c)
    if cmd == "free":
        n = int(sys.argv[2])
        for key, _s, _z in acked()[-n:]:
            c.request("DELETE", f"/{BUCKET}/{key}")
        keep = [e for e in acked()[:-n]]
        with open(STATE, "w", encoding="utf-8") as fh:
            for k, s, z in keep:
                fh.write(f"{k} {s} {z}\n")
        t0 = time.monotonic()
        while True:
            st, msg = put(c, "nt-ci-full-resume", 1024 * 1024)
            if st == 200 or time.monotonic() - t0 > 400:
                break
            time.sleep(5)
        print(f"after freeing {n} objects, write resumed: HTTP {st} {msg} after {time.monotonic() - t0:.0f} s")
        print("health:", health(c))
        return verify(c)
    if cmd == "verify":
        print("health:", health(c))
        return verify(c)
    return 2


if __name__ == "__main__":
    sys.exit(main())
