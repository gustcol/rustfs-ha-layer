"""Writer and verifier for the power-loss test.

  powerloss.py write LOG [--seconds N] [--threads N] [--tag TAG]
      Write objects with single PutObject calls until stopped. A line "key sha256 size epoch_ms" is appended to LOG
      (and fsynced) only after the server answered 200. LOG lives on the machine that runs the writer, which is not
      the machine that gets its power cut.
  powerloss.py verify LOG [--all-logs GLOB] [--extras-ok FILE]
      Read back every object acknowledged in LOG: status, SHA-256, size and user metadata must match. Then list the
      bucket prefix and look at every key that no log acknowledges: it is fine if it is complete (its body hashes to the
      SHA-256 in its own metadata and its size matches the size in the key), a failure if it is truncated or corrupt.
      Prints one "RESULT {json}" line; exit status 1 on any missing, corrupt or partial object.
  powerloss.py sweep GLOB
      Verify the objects of every log that matches GLOB (the final pass over all cycles).
  powerloss.py clean GLOB
      Delete every key acknowledged in the matching logs and every extra key under the prefix.

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV (S3_ACCESS_KEY / S3_SECRET_KEY lines), optional S3_CA_FILE.
Keys are pl/<tag>/<random>-<size>. Each object body is random bytes; the SHA-256 of the body is kept in the
user metadata sha256 and in the log, so an object can be judged from the server alone.
"""
from __future__ import annotations

import argparse
import glob
import hashlib
import json
import os
import random
import re
import secrets
import sys
import threading
import time
import xml.etree.ElementTree as ET  # only parses answers from the server under test; stdlib is all the pinned image has

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

BUCKET = os.environ.get("S3_BUCKET", "")
PREFIX = "pl/"
KIB = 1024
MIB = 1024 * 1024


def client(timeout: float = 30.0) -> Client:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    return Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""), timeout=timeout)


def pick_size(rng: random.Random) -> int:
    """Size profile of the application: 20 KB to 25 MB, mostly under 2 MB, both sides of the 128 KiB inline limit."""
    x = rng.random()
    if x < 0.55:
        return rng.randint(20 * KIB, 128 * KIB)
    if x < 0.90:
        return rng.randint(128 * KIB + 1, 2 * MIB)
    if x < 0.98:
        return rng.randint(2 * MIB + 1, 10 * MIB)
    return rng.randint(10 * MIB + 1, 25 * MIB)


def writer(log: str, seconds: float, threads: int, tag: str) -> int:
    lock = threading.Lock()
    stop = time.monotonic() + seconds

    def work(tid: int) -> None:
        c = client()
        rng = random.Random(secrets.randbits(64))
        n = 0
        while time.monotonic() < stop:
            n += 1
            size = pick_size(rng)
            key = f"{PREFIX}{tag}/{secrets.token_hex(6)}-{size}"
            data = os.urandom(size)
            sha = hashlib.sha256(data).hexdigest()
            hdrs = {"content-type": "application/octet-stream", "x-amz-meta-sha256": sha, "x-amz-meta-seq": f"{tid}-{n}", "x-amz-meta-doc": "fiscal"}
            try:
                r = c.request("PUT", f"/{BUCKET}/{key}", body=data, headers=hdrs)
            except OSError:
                time.sleep(0.2)
                continue
            if r.status == 200:
                line = f"{key} {sha} {size} {int(time.time() * 1000)}\n"
                with lock:
                    fd = os.open(log, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
                    os.write(fd, line.encode())
                    os.fsync(fd)
                    os.close(fd)
            else:
                time.sleep(0.2)

    ts = [threading.Thread(target=work, args=(i,)) for i in range(threads)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return 0


def entries(logs: list[str]) -> dict[str, tuple[str, int]]:
    out: dict[str, tuple[str, int]] = {}
    for log in logs:
        if not os.path.exists(log):
            continue
        for line in open(log, encoding="utf-8"):
            p = line.split()
            if len(p) >= 3:
                out[p[0]] = (p[1], int(p[2]))
    return out


def get(c: Client, key: str):  # noqa: ANN201
    last: OSError | None = None
    for _attempt in range(6):
        try:
            return c.request("GET", f"/{BUCKET}/{key}")
        except OSError as e:
            last = e
            time.sleep(2)
    raise last if last else OSError("unreachable")


def list_keys(c: Client) -> dict[str, int]:
    """Every key under the prefix with its listed size."""
    out: dict[str, int] = {}
    token = ""
    while True:
        q = {"list-type": "2", "prefix": PREFIX}
        if token:
            q["continuation-token"] = token
        r = None
        for _attempt in range(6):
            try:
                r = c.request("GET", f"/{BUCKET}", query=q)
                break
            except OSError:
                time.sleep(2)
        if r is None or r.status != 200:
            raise SystemExit(f"list failed: {r.status if r else 'unreachable'}")
        root = ET.fromstring(r.body)
        ns = re.match(r"\{.*\}", root.tag)
        p = ns.group(0) if ns else ""
        for e in root.findall(f"{p}Contents"):
            k = e.findtext(f"{p}Key") or ""
            out[k] = int(e.findtext(f"{p}Size") or "0")
        if (root.findtext(f"{p}IsTruncated") or "").lower() == "true":
            token = root.findtext(f"{p}NextContinuationToken") or ""
        else:
            return out


def check_acked(c: Client, ents: dict[str, tuple[str, int]], res: dict[str, object]) -> None:
    ok = 0
    missing: list[str] = []
    corrupt: list[str] = []
    for key, (sha, size) in ents.items():
        try:
            r = get(c, key)
        except OSError:
            corrupt.append(f"{key} unreadable")
            continue
        if r.status == 404:
            missing.append(key)
        elif r.status != 200:
            corrupt.append(f"{key} status {r.status}")
        elif len(r.body) != size:
            corrupt.append(f"{key} size {len(r.body)} expected {size}")
        elif hashlib.sha256(r.body).hexdigest() != sha:
            corrupt.append(f"{key} sha mismatch")
        elif r.headers.get("x-amz-meta-sha256") != sha or r.headers.get("x-amz-meta-doc") != "fiscal":
            corrupt.append(f"{key} metadata mismatch")
        else:
            ok += 1
    res.update(acknowledged=len(ents), verified=ok, missing=len(missing), corrupt=len(corrupt))
    for k in missing:
        print("MISSING", k)
    for k in corrupt:
        print("CORRUPT", k)


def check_extras(c: Client, listed: dict[str, int], known: set[str], ok_file: str, res: dict[str, object]) -> None:
    cleared: set[str] = set()
    if ok_file and os.path.exists(ok_file):
        cleared = {line.strip() for line in open(ok_file, encoding="utf-8") if line.strip()}
    extras = [k for k in listed if k not in known]
    good = 0
    bad: list[str] = []
    for key in extras:
        if key in cleared:
            good += 1
            continue
        m = re.search(r"-(\d+)$", key)
        try:
            r = get(c, key)
        except OSError:
            bad.append(f"{key} unreadable")
            continue
        if r.status != 200:
            bad.append(f"{key} status {r.status}")
        elif m is None or len(r.body) != int(m.group(1)):
            bad.append(f"{key} partial: {len(r.body)} bytes, key says {m.group(1) if m else '?'}")
        elif hashlib.sha256(r.body).hexdigest() != r.headers.get("x-amz-meta-sha256"):
            bad.append(f"{key} corrupt: body does not match its metadata")
        else:
            good += 1
            if ok_file:
                with open(ok_file, "a", encoding="utf-8") as f:
                    f.write(key + "\n")
    res.update(extra_complete=good, partial=len(bad))
    for k in bad:
        print("PARTIAL", k)


def verify(log: str, all_logs: str, extras_ok: str) -> int:
    c = client(120)
    mine = entries([log])
    res: dict[str, object] = {}
    check_acked(c, mine, res)
    # earlier cycles: every key must still be listed with the size that was acknowledged
    everything = entries(sorted(glob.glob(all_logs))) if all_logs else mine
    listed = list_keys(c)
    gone = [k for k, (_s, z) in everything.items() if k not in listed or listed[k] != z]
    res["earlier_gone_or_resized"] = len([k for k in gone if k not in mine])
    for k in gone:
        if k not in mine:
            print("EARLIER-GONE", k)
    check_extras(c, listed, set(everything), extras_ok, res)
    print("RESULT " + json.dumps(res, sort_keys=True))
    bad = int(str(res["missing"])) + int(str(res["corrupt"])) + int(str(res["partial"])) + int(str(res["earlier_gone_or_resized"]))
    return 0 if bad == 0 else 1


def sweep(pattern: str, extras_ok: str) -> int:
    c = client(120)
    ents = entries(sorted(glob.glob(pattern)))
    res: dict[str, object] = {}
    check_acked(c, ents, res)
    check_extras(c, list_keys(c), set(ents), extras_ok, res)
    print("RESULT " + json.dumps(res, sort_keys=True))
    bad = int(str(res["missing"])) + int(str(res["corrupt"])) + int(str(res["partial"]))
    return 0 if bad == 0 else 1


def clean(pattern: str) -> int:
    c = client()
    keys = set(entries(sorted(glob.glob(pattern)))) | set(list_keys(c))
    for key in keys:
        c.request("DELETE", f"/{BUCKET}/{key}")
    print(f"deleted {len(keys)} keys")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("write")
    w.add_argument("log")
    w.add_argument("--seconds", type=float, default=120)
    w.add_argument("--threads", type=int, default=4)
    w.add_argument("--tag", default="x")
    v = sub.add_parser("verify")
    v.add_argument("log")
    v.add_argument("--all-logs", default="")
    v.add_argument("--extras-ok", default="")
    s = sub.add_parser("sweep")
    s.add_argument("glob")
    s.add_argument("--extras-ok", default="")
    cl = sub.add_parser("clean")
    cl.add_argument("glob")
    a = ap.parse_args()
    if a.cmd == "write":
        return writer(a.log, a.seconds, a.threads, a.tag)
    if a.cmd == "verify":
        return verify(a.log, a.all_logs, a.extras_ok)
    if a.cmd == "sweep":
        return sweep(a.glob, a.extras_ok)
    return clean(a.glob)


if __name__ == "__main__":
    sys.exit(main())
