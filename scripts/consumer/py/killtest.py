"""Writer and verifier for the kill-cycle test.

  killtest.py write LOG [seconds]   write objects until stopped; append "key sha256 size" to LOG only after a 200 answer
  killtest.py verify LOG            read back every logged key and compare the SHA-256; exit 1 on any mismatch
  killtest.py clean LOG             delete every logged key

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV (S3_ACCESS_KEY / S3_SECRET_KEY lines), optional S3_CA_FILE.
Keys start with nt-ci-kill-. The content of each object embeds its own key and a counter (hashed in the log).
"""
from __future__ import annotations

import hashlib
import os
import random
import secrets
import sys
import threading
import time

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

BUCKET = os.environ["S3_BUCKET"]


def client(timeout: float = 15.0) -> Client:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    return Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""), timeout=timeout)


def writer(log: str, seconds: float) -> int:
    lock = threading.Lock()
    stop = time.monotonic() + seconds
    sizes = [0, 1, 700, 2048, 60000, 300000, 1500000, 5242880]

    def work(tid: int) -> None:
        c = client()
        n = 0
        while time.monotonic() < stop:
            n += 1
            key = f"nt-ci-kill-{secrets.token_hex(6)}"
            size = random.choice(sizes)
            data = hashlib.sha256(key.encode()).digest() * (size // 32 + 1)
            data = data[:size]
            try:
                r = c.request("PUT", f"/{BUCKET}/{key}", body=data)
            except OSError:
                time.sleep(0.2)
                continue
            if r.status == 200:
                line = f"{key} {hashlib.sha256(data).hexdigest()} {size}\n"
                with lock:
                    fd = os.open(log, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
                    os.write(fd, line.encode())
                    os.fsync(fd)
                    os.close(fd)
            else:
                time.sleep(0.2)

    ts = [threading.Thread(target=work, args=(i,)) for i in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return 0


def entries(log: str) -> list[tuple[str, str, int]]:
    out = []
    if os.path.exists(log):
        for line in open(log, encoding="utf-8"):
            p = line.split()
            if len(p) == 3:
                out.append((p[0], p[1], int(p[2])))
    return out


def verify(log: str) -> int:
    c = client(60)
    ents = entries(log)
    missing = bad = ok = 0
    for key, sha, size in ents:
        r = None
        for _attempt in range(5):
            try:
                r = c.request("GET", f"/{BUCKET}/{key}")
                break
            except OSError:
                time.sleep(1)
        if r is None:
            bad += 1
            print("UNREADABLE", key)
        elif r.status == 404:
            missing += 1
            print("MISSING", key)
        elif r.status != 200 or hashlib.sha256(r.body).hexdigest() != sha or len(r.body) != size:
            bad += 1
            print("CORRUPT", key, r.status)
        else:
            ok += 1
    print(f"verified {len(ents)} acknowledged objects: ok={ok} missing={missing} corrupt={bad}")
    return 0 if missing == 0 and bad == 0 else 1


def clean(log: str) -> int:
    c = client()
    for key, _s, _z in entries(log):
        c.request("DELETE", f"/{BUCKET}/{key}")
    return 0


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "write":
        sys.exit(writer(sys.argv[2], float(sys.argv[3]) if len(sys.argv) > 3 else 600))
    if cmd == "verify":
        sys.exit(verify(sys.argv[2]))
    if cmd == "clean":
        sys.exit(clean(sys.argv[2]))
    sys.exit(2)
