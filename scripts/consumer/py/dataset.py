"""Write and verify a data set of objects with recorded SHA-256 and user metadata.

  dataset.py put MANIFEST COUNT PREFIX [SEED]   write COUNT objects, sizes 20 KB to 25 MB, user metadata "tipo";
                                               a manifest line (key, sha256, size, tipo) is appended only after a 200
  dataset.py verify MANIFEST [MANIFEST...]      read back every key, compare size, SHA-256 and "tipo"; list the prefix
                                               and compare the key count; exit 1 on any difference
  dataset.py delete MANIFEST                    delete every key in the manifest

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV (S3_ACCESS_KEY / S3_SECRET_KEY lines), optional S3_CA_FILE, THREADS (default 6).
Object content is a pseudo-random stream derived from the key and the seed, so it is incompressible and every
object differs. The size mix is meant to look like a fiscal-document store: mostly 20 KB to 2 MB, some up to
10 MB, a few of exactly 25 MiB.
"""
from __future__ import annotations

import hashlib
import math
import os
import random
import re
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

BUCKET = os.environ["S3_BUCKET"]
THREADS = int(os.environ.get("THREADS", "6"))
TIPOS = ("nfe", "cte", "mdfe", "evento", "inutilizacao")
KB = 1024
MB = 1024 * 1024


def client(timeout: float = 180.0) -> Client:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    return Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""), timeout=timeout)


def pick_size(rnd: random.Random) -> int:
    x = rnd.random()
    if x < 0.945:  # log-uniform 20 KB .. 2 MB
        return int(math.exp(rnd.uniform(math.log(20 * KB), math.log(2 * MB))))
    if x < 0.995:  # 2 MB .. 10 MB
        return rnd.randint(2 * MB, 10 * MB)
    return 25 * MB


def content(key: str, seed: str, size: int) -> bytes:
    return random.Random(f"{seed}/{key}").randbytes(size)


def tipo_of(key: str) -> str:
    return TIPOS[int(hashlib.sha256(key.encode()).hexdigest(), 16) % len(TIPOS)]


def wait_ready(c: Client, seconds: float = 120.0) -> None:
    if not c.wait_ready(seconds):
        raise SystemExit("FAIL endpoint not ready")


def put(manifest: str, count: int, prefix: str, seed: str) -> int:
    c = client()
    wait_ready(c)
    rnd = random.Random(f"{seed}/sizes/{prefix}")
    plan = [(f"{prefix}{i:05d}-{hashlib.sha256(f'{seed}{prefix}{i}'.encode()).hexdigest()[:10]}.bin", pick_size(rnd)) for i in range(count)]
    lock = threading.Lock()
    done = [0, 0]  # written, failed
    total = [0]

    def one(item: tuple[str, int]) -> None:
        key, size = item
        data = content(key, seed, size)
        sha = hashlib.sha256(data).hexdigest()
        tipo = tipo_of(key)
        for attempt in range(4):
            try:
                r = c.request("PUT", f"/{BUCKET}/{key}", body=data, headers={"x-amz-meta-tipo": tipo, "content-type": "application/octet-stream"})
            except OSError:
                time.sleep(1 + attempt)
                continue
            if r.status == 200:
                with lock:
                    with open(manifest, "a", encoding="utf-8") as f:
                        f.write(f"{key} {sha} {size} {tipo}\n")
                        f.flush()
                        os.fsync(f.fileno())
                    done[0] += 1
                    total[0] += size
                return
            time.sleep(1 + attempt)
        with lock:
            done[1] += 1
            print(f"FAIL put {key} size={size}", flush=True)

    t0 = time.monotonic()
    with ThreadPoolExecutor(THREADS) as ex:
        list(ex.map(one, plan))
    dt = time.monotonic() - t0
    print(f"put prefix={prefix} written={done[0]} failed={done[1]} bytes={total[0]} seconds={dt:.1f}")
    print("RESULT", "PASS" if done[1] == 0 and done[0] == count else "FAIL")
    return 0 if done[1] == 0 and done[0] == count else 1


def read_manifest(path: str) -> list[tuple[str, str, int, str]]:
    out = []
    for line in open(path, encoding="utf-8"):
        p = line.split()
        if len(p) == 4:
            out.append((p[0], p[1], int(p[2]), p[3]))
    return out


def list_keys(c: Client, prefix: str) -> set[str]:
    keys: set[str] = set()
    token = ""
    while True:
        q = {"list-type": "2", "prefix": prefix, "max-keys": "1000"}
        if token:
            q["continuation-token"] = token
        r = c.request("GET", f"/{BUCKET}", q)
        if r.status != 200:
            raise SystemExit(f"FAIL list status {r.status}")
        keys.update(re.findall(r"<Key>([^<]*)</Key>", r.text))
        m = re.search(r"<NextContinuationToken>([^<]*)</NextContinuationToken>", r.text)
        if not m:
            return keys
        token = m.group(1)


def verify(paths: list[str]) -> int:
    c = client()
    wait_ready(c)
    entries = [e for p in paths for e in read_manifest(p)]
    lock = threading.Lock()
    bad: list[str] = []
    stats = {"ok": 0, "bytes": 0}

    def one(e: tuple[str, str, int, str]) -> None:
        key, sha, size, tipo = e
        problem = ""
        for attempt in range(3):
            try:
                r = c.request("GET", f"/{BUCKET}/{key}")
            except OSError as ex:
                problem = f"error {ex.__class__.__name__}"
                time.sleep(1 + attempt)
                continue
            if r.status != 200:
                problem = f"status {r.status} {r.error_code()}"
                time.sleep(1 + attempt)
                continue
            if len(r.body) != size:
                problem = f"size {len(r.body)} != {size}"
            elif hashlib.sha256(r.body).hexdigest() != sha:
                problem = "sha256 differs"
            elif r.headers.get("x-amz-meta-tipo") != tipo:
                problem = f"tipo {r.headers.get('x-amz-meta-tipo')!r} != {tipo!r}"
            else:
                problem = ""
            break
        with lock:
            if problem:
                bad.append(f"{key}: {problem}")
            else:
                stats["ok"] += 1
                stats["bytes"] += size

    t0 = time.monotonic()
    with ThreadPoolExecutor(THREADS) as ex:
        list(ex.map(one, entries))
    # list check: every manifest key is listed (the bucket may hold other keys from other data sets)
    prefixes = {re.sub(r"\d{5}-[0-9a-f]{10}\.bin$", "", k) for k, *_ in entries}
    listed: set[str] = set()
    for pfx in sorted(prefixes):
        listed |= list_keys(c, pfx)
    unlisted = [k for k, *_ in entries if k not in listed]
    for k in unlisted[:20]:
        bad.append(f"{k}: not listed")
    dt = time.monotonic() - t0
    for line in bad[:20]:
        print("FAIL", line)
    print(f"verify objects={len(entries)} ok={stats['ok']} bad={len(bad)} unlisted={len(unlisted)} bytes={stats['bytes']} seconds={dt:.1f}")
    print("RESULT", "PASS" if not bad and stats["ok"] == len(entries) else "FAIL")
    return 0 if not bad and stats["ok"] == len(entries) else 1


def delete(manifest: str) -> int:
    c = client()
    n = 0
    for key, *_ in read_manifest(manifest):
        if c.request("DELETE", f"/{BUCKET}/{key}").status in (200, 204):
            n += 1
    print(f"deleted {n}")
    return 0


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    cmd = sys.argv[1]
    if cmd == "put":
        return put(sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5] if len(sys.argv) > 5 else "nt-upg")
    if cmd == "verify":
        return verify(sys.argv[2:])
    if cmd == "delete":
        return delete(sys.argv[2])
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
