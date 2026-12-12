"""Read and write loop for node-loss tests. Run it while another process kills and restarts nodes.

Writers (one thread per key subset) overwrite a fixed set of keys with versioned, self-checking bodies (the body carries its key, version and a
SHA-256 of itself). Readers read random keys and check: the body hash is right (no corruption), and the version is not
older than the last version acknowledged before the read started (no stale read). At the end every key is read once
more: its version must lie between the last acknowledged and the last attempted version.

  haloop.py run SECONDS [KEYS]     prints one summary line; exit 1 on any corruption, stale read or lost write

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV, S3_CA_FILE (optional). Keys: nt-ci-ha-<n>.
"""
from __future__ import annotations

import hashlib
import os
import random
import sys
import threading
import time

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

BUCKET = os.environ["S3_BUCKET"]
lock = threading.Lock()
acked: dict[str, int] = {}
attempted: dict[str, int] = {}
stats = {"put_ok": 0, "put_fail": 0, "get_ok": 0, "get_fail": 0, "stale": 0, "corrupt": 0}
codes: dict[str, int] = {}
T0 = time.monotonic()
fail_times: list[float] = []


def note(kind: str, what: object) -> None:
    with lock:
        k = f"{kind}:{what}"
        codes[k] = codes.get(k, 0) + 1
        fail_times.append(time.monotonic() - T0)


def client() -> Client:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    return Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""), timeout=10)


def body(key: str, version: int) -> bytes:
    pad = hashlib.sha256(f"{key}/{version}".encode()).hexdigest() * random.choice([1, 20, 2000])
    head = f"{key} {version} "
    h = hashlib.sha256((head + pad).encode()).hexdigest()
    return f"{head}{h} {pad}".encode()


def parse(data: bytes) -> tuple[str, int] | None:
    try:
        key, ver, h, pad = data.decode().split(" ", 3)
    except ValueError:
        return None
    if hashlib.sha256(f"{key} {ver} {pad}".encode()).hexdigest() != h:
        return None
    return key, int(ver)


def writer(keys: list[str], stop: float) -> None:
    # each key has exactly one writer thread, so acknowledged versions of a key are strictly ordered
    c = client()
    while time.monotonic() < stop:
        k = random.choice(keys)
        with lock:
            v = attempted.get(k, 0) + 1
            attempted[k] = v
        try:
            r = c.request("PUT", f"/{BUCKET}/{k}", body=body(k, v))
            ok = r.status == 200
            if not ok:
                note("put", r.status)
        except OSError as e:
            ok = False
            note("put", repr(e)[:70])
        with lock:
            if ok:
                acked[k] = max(acked.get(k, 0), v)
                stats["put_ok"] += 1
            else:
                stats["put_fail"] += 1
        if not ok:
            time.sleep(0.2)
        # the client opens one connection per request; pace it so the tool container does not run out of
        # ephemeral ports (OSError 99), which would look like a server failure
        time.sleep(0.03)


def reader(keys: list[str], stop: float) -> None:
    c = client()
    while time.monotonic() < stop:
        k = random.choice(keys)
        with lock:
            floor = acked.get(k, 0)
        try:
            r = c.request("GET", f"/{BUCKET}/{k}")
        except OSError as e:
            note("get", repr(e)[:70])
            with lock:
                stats["get_fail"] += 1
            time.sleep(0.2)
            continue
        with lock:
            if r.status == 404 and floor == 0:
                stats["get_ok"] += 1
            elif r.status != 200:
                stats["get_fail"] += 1
                codes[f"get:{r.status}"] = codes.get(f"get:{r.status}", 0) + 1
                fail_times.append(time.monotonic() - T0)
            else:
                p = parse(r.body)
                if p is None or p[0] != k:
                    stats["corrupt"] += 1
                elif p[1] < floor:
                    stats["stale"] += 1
                else:
                    stats["get_ok"] += 1
        time.sleep(0.01)


def windows(ts: list[float]) -> list[tuple[float, float]]:
    out: list[tuple[float, float]] = []
    start = prev = ts[0]
    for t in ts[1:]:
        if t - prev > 3:
            out.append((start, prev))
            start = t
        prev = t
    out.append((start, prev))
    return out


def main() -> int:
    seconds = float(sys.argv[2])
    nkeys = int(sys.argv[3]) if len(sys.argv) > 3 else 60
    keys = [f"nt-ci-ha-{i:03d}" for i in range(nkeys)]
    stop = time.monotonic() + seconds
    ts = [threading.Thread(target=writer, args=(keys[i::4], stop)) for i in range(4)] + [threading.Thread(target=reader, args=(keys, stop)) for _ in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    c = client()
    lost = bad = 0
    for k in keys:
        if attempted.get(k, 0) == 0:
            continue
        for _ in range(60):
            try:
                r = c.request("GET", f"/{BUCKET}/{k}")
            except OSError:
                time.sleep(1)
                continue
            if r.status == 200 or r.status == 404:
                break
            time.sleep(1)
        p = parse(r.body) if r.status == 200 else None
        if r.status == 404 and acked.get(k, 0) > 0:
            lost += 1
        elif r.status == 200 and p is None:
            bad += 1
        elif p is not None and not (acked.get(k, 0) <= p[1] <= attempted[k]):
            lost += 1
        c.request("DELETE", f"/{BUCKET}/{k}")
    print(f"failure kinds: {codes}")
    if fail_times:
        print("failures cluster in seconds: " + ", ".join(f"{int(a)}-{int(b)}" for a, b in windows(sorted(fail_times))))
    print(f"summary: {stats} final_lost_or_regressed={lost} final_corrupt={bad}")
    ok = stats["stale"] == 0 and stats["corrupt"] == 0 and lost == 0 and bad == 0
    print("RESULT", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
