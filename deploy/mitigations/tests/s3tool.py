"""Small S3 client for the mitigation tests: one round of operations, or a timed load.

  s3tool.py ops  [--prefix P]            PUT, GET, DELETE of one small object, one line per operation
  s3tool.py fill --count N --size B      PUT N objects until the first failure, print how many worked
  s3tool.py delfill --count N            DELETE the first N objects of a fill
  s3tool.py load --seconds S --threads T [--keepalive] [--writes PCT]
                                         timed mixed load; one summary line plus a per-second table

Credentials come from files (S3_ACCESS_KEY_FILE, S3_SECRET_KEY_FILE). The endpoint is S3_ENDPOINT
(host:port). Standard library only; it reuses the canary's signer.
"""

from __future__ import annotations

import argparse
import http.client
import importlib.util
import json
import os
import sys
import threading
import time
import urllib.parse
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
CANARY = os.environ.get("CANARY_PY", os.path.join(HERE, "..", "canary", "canary.py"))
_spec = importlib.util.spec_from_file_location("canary", CANARY)
assert _spec is not None and _spec.loader is not None
canary = importlib.util.module_from_spec(_spec)
sys.modules["canary"] = canary
_spec.loader.exec_module(canary)

# https to the endpoint when CANARY_SCHEME=https and CANARY_CA_FILE are set (verified, as the canary does it)
TLS = canary.tls_context()
ENDPOINT = os.environ.get("S3_ENDPOINT", "rustfs:8080")
BUCKET = os.environ.get("S3_BUCKET", "mitig-test")
ACCESS = canary.read_secret(os.environ.get("S3_ACCESS_KEY_FILE", "/run/secrets/access_key"))
SECRET = canary.read_secret(os.environ.get("S3_SECRET_KEY_FILE", "/run/secrets/secret_key"))


def call(method: str, path: str, body: bytes = b"", conn: http.client.HTTPConnection | None = None,
         timeout: float = 15.0) -> tuple[str, float, str]:
    """Return (status or error name, seconds, error code from the body)."""
    headers = canary.sign(method, ENDPOINT, path, "", body, ACCESS, SECRET, "us-east-1")
    own = conn is None
    c = conn or canary.connect(ENDPOINT, timeout, TLS)
    began = time.monotonic()
    try:
        c.request(method, urllib.parse.quote(path, safe="/-_.~"), body=body or None, headers=headers)
        resp = c.getresponse()
        data = resp.read(4096).decode("utf-8", "replace")
        code = canary._code(data) if resp.status >= 400 else ""
        if resp.getheader("X-Ha-Reason"):
            code += "(proxy)"  # answered by HAProxy itself, not by RustFS
        return str(resp.status), time.monotonic() - began, code
    except (OSError, http.client.HTTPException) as exc:
        return type(exc).__name__, time.monotonic() - began, ""
    finally:
        if own:
            c.close()


def ensure_bucket() -> None:
    status, _, _ = call("HEAD", f"/{BUCKET}")
    if status == "404":
        call("PUT", f"/{BUCKET}")


def cmd_ops(args: argparse.Namespace) -> int:
    ensure_bucket()
    key = f"/{BUCKET}/{args.prefix}ops-{int(time.time() * 1000)}"
    out = []
    for method, body in (("PUT", os.urandom(4096)), ("GET", b""), ("DELETE", b"")):
        status, secs, code = call(method, key, body)
        out.append(f"{method} {status}{(' ' + code) if code else ''} {secs * 1000:.0f}ms")
    print(" | ".join(out))
    return 0


def cmd_fill(args: argparse.Namespace) -> int:
    ensure_bucket()
    ok = 0
    body = os.urandom(args.size)
    last = ""
    for i in range(args.count):
        status, _, code = call("PUT", f"/{BUCKET}/fill/{args.tag}-{i:06d}", body)
        if status != "200":
            last = f"{status} {code}"
            break
        ok += 1
    print(f"fill: {ok} objects of {args.size} bytes stored; stopped with {last or 'count reached'}")
    return 0


def cmd_anon(args: argparse.Namespace) -> int:
    """Unsigned PUT and DELETE (what a plain HAProxy http-check could send): answered before quorum matters."""
    out = []
    for method, body in (("PUT", b"x" * 16), ("DELETE", b"")):
        conn = canary.connect(ENDPOINT, 15, TLS)
        began = time.monotonic()
        try:
            conn.request(method, f"/{BUCKET}/anon-probe", body=body or None)
            resp = conn.getresponse()
            data = resp.read(2048).decode("utf-8", "replace")
            out.append(f"{method} {resp.status} {canary._code(data)} {(time.monotonic() - began) * 1000:.0f}ms")
        except (OSError, http.client.HTTPException) as exc:
            out.append(f"{method} {type(exc).__name__}")
        finally:
            conn.close()
    print("anonymous: " + " | ".join(out))
    return 0


def cmd_try(args: argparse.Namespace) -> int:
    """One PUT of --size bytes, one DELETE of the fill object --delete-index, one line of statuses."""
    ensure_bucket()
    out = []
    p, _, pc = call("PUT", f"/{BUCKET}/try/{int(time.time() * 1000)}", os.urandom(args.size), timeout=20)
    out.append(f"PUT {args.size}B {p}{(' ' + pc) if pc else ''}")
    d, _, dc = call("DELETE", f"/{BUCKET}/fill/{args.tag}-{args.delete_index:06d}", timeout=20)
    out.append(f"DELETE {d}{(' ' + dc) if dc else ''}")
    print(" | ".join(out))
    return 0


def cmd_delfill(args: argparse.Namespace) -> int:
    """DELETE the first N objects written by "fill" with the same tag."""
    counts: Counter[str] = Counter()
    for i in range(args.count):
        status, _, code = call("DELETE", f"/{BUCKET}/fill/{args.tag}-{i:06d}")
        counts[status + (f" {code}" if code else "")] += 1
    print(f"delete-fill: {dict(counts)}")
    return 0


def cmd_load(args: argparse.Namespace) -> int:
    ensure_bucket()
    stop = time.monotonic() + args.seconds
    start = time.time()
    lock = threading.Lock()
    total: Counter[str] = Counter()
    per_sec: dict[int, Counter[str]] = {}
    ok_times: list[float] = []
    slowest = [0.0]

    def worker(idx: int) -> None:
        conn = canary.connect(ENDPOINT, 15, TLS) if args.keepalive else None
        n = 0
        while time.monotonic() < stop:
            n += 1
            write = (n * 7 + idx) % 100 < args.writes
            key = f"/{BUCKET}/load/{idx}-{n % 50}"
            if write:
                status, secs, _ = call("PUT", key, os.urandom(2048), conn)
            else:
                status, secs, _ = call("GET", key, b"", conn)
                if status == "404":
                    status = "200"  # a read of an object nobody wrote yet is a healthy answer
            if conn is not None and status not in ("200", "204", "404"):
                conn.close()
                conn = canary.connect(ENDPOINT, 15, TLS)
            with lock:
                label = f"{'W' if write else 'R'}{status}"
                total[label] += 1
                per_sec.setdefault(int(time.time() - start), Counter())[label] += 1
                if status == "200":
                    ok_times.append(time.time() - start)
                slowest[0] = max(slowest[0], secs)
        if conn is not None:
            conn.close()

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(args.threads)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    bad = sum(v for k, v in total.items() if k[1:] not in ("200", "204"))
    ok_times.sort()
    gap = max((b - a for a, b in zip(ok_times, ok_times[1:])), default=0.0)
    print(f"load: {sum(total.values())} requests, {bad} failed, longest gap between successes {gap:.2f}s, "
          f"slowest {slowest[0]:.2f}s, {dict(sorted(total.items()))}")
    if args.table:
        for sec in sorted(per_sec):
            fails = {k: v for k, v in per_sec[sec].items() if k[1:] not in ("200", "204")}
            if fails:
                print(f"  t+{sec}s {fails}")
    return 0


def cmd_watch(args: argparse.Namespace) -> int:
    """Poll PUT, GET and DELETE once per interval and print a line whenever the picture changes."""
    ensure_bucket()
    fixed = f"/{BUCKET}/fixed-object"
    call("PUT", fixed, b"x" * 4096)
    last = ""
    count = 0
    lat: list[float] = []
    fails: list[tuple[float, float]] = []  # (epoch, seconds) of failed PUTs
    get_fail = del_fail = polls = 0
    end = time.monotonic() + args.seconds
    n = 0
    while time.monotonic() < end:
        n += 1
        began = time.monotonic()
        p, ps, pc = call("PUT", f"/{BUCKET}/watch/{n % 20}", os.urandom(2048), timeout=args.timeout)
        g, gs, gc = call("GET", fixed, timeout=args.timeout)
        d, ds, dc = call("DELETE", f"/{BUCKET}/watch/{n % 20}", timeout=args.timeout)
        polls += 1
        if p != "200":
            fails.append((time.time(), ps))
        get_fail += g != "200"
        del_fail += d not in ("200", "204")
        now = f"PUT {p} {pc}|GET {g} {gc}|DELETE {d} {dc}"
        if now != last:
            if last:
                print(f"           ... previous state: {count} polls, PUT {min(lat) * 1000:.0f} to {max(lat) * 1000:.0f} ms", flush=True)
            print(f"{time.time():.2f} {now}", flush=True)
            last, count, lat = now, 0, []
        count += 1
        lat.append(ps)
        time.sleep(max(0.0, args.interval - (time.monotonic() - began)))
    if last:
        print(f"           ... last state: {count} polls, PUT {min(lat) * 1000:.0f} to {max(lat) * 1000:.0f} ms", flush=True)
    slow = [f for f in fails if f[1] >= 1.0]
    print(
        f"SUMMARY {fails[0][0] if fails else 0:.2f} {fails[-1][0] if fails else 0:.2f} polls={polls} "
        f"put_fail={len(fails)} put_fail_slow={len(slow)} put_fail_fast={len(fails) - len(slow)} "
        f"put_fail_max_ms={max((f[1] for f in fails), default=0) * 1000:.0f} "
        f"put_fail_total_wait_s={sum(f[1] for f in fails):.1f} get_fail={get_fail} delete_fail={del_fail}",
        flush=True,
    )
    return 0


def cmd_ipcheck(args: argparse.Namespace) -> int:
    """Does a client-supplied X-Forwarded-For pass an aws:SourceIp policy? A user may read one object only from
    --allowed. The request is sent through the endpoint and straight to each --direct node, with and without a
    spoofed header (an address inside the allowed range). 200 means the policy was bypassed."""
    ensure_bucket()
    key = f"/{BUCKET}/ip-probe"
    call("PUT", key, b"ip-check")
    user, secret = "ipuser" + os.urandom(4).hex(), os.urandom(16).hex()
    policy = json.dumps(
        {
            "Version": "2012-10-17",
            "Statement": [
                {
                    "Effect": "Allow",
                    "Action": ["s3:GetObject"],
                    "Resource": [f"arn:aws:s3:::{BUCKET}/*"],
                    "Condition": {"IpAddress": {"aws:SourceIp": [args.allowed]}},
                }
            ],
        }
    ).encode()
    name = "ipcheck-" + user
    steps = [
        ("add-user", "/rustfs/admin/v3/add-user", f"accessKey={user}", json.dumps({"secretKey": secret, "status": "enabled"}).encode()),
        ("add-policy", "/rustfs/admin/v3/add-canned-policy", f"name={name}", policy),
        ("attach", "/rustfs/admin/v3/set-user-or-group-policy", f"isGroup=false&policyName={name}&userOrGroup={user}", b""),
    ]
    for label, path, query, body in steps:
        status, _ = canary.admin_call(ENDPOINT, "PUT", path, query, body, ACCESS, SECRET, "us-east-1", TLS)
        if status != 200:
            print(f"setup failed at {label}: HTTP {status}")
            return 1
    time.sleep(1.0)
    spoof = args.spoof
    for label, endpoint in [("through the proxy", ENDPOINT)] + [(f"straight to {d}", d) for d in args.direct]:
        for header in (None, spoof):
            headers = canary.sign("GET", endpoint, key, "", b"", user, secret, "us-east-1")
            if header:
                headers["X-Forwarded-For"] = header  # not part of the signature, like a real proxy header
            try:
                conn = canary.connect(endpoint, 5, TLS)
                conn.request("GET", key, headers=headers)
                resp = conn.getresponse()
                data = resp.read(2048).decode("utf-8", "replace")
                result = f"HTTP {resp.status} {canary._code(data)}".strip()
            except OSError as exc:
                result = f"no connection ({type(exc).__name__})"
            print(f"{label:28} X-Forwarded-For {header or 'none':12} -> {result}", flush=True)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("ops")
    p.add_argument("--prefix", default="")
    p.set_defaults(fn=cmd_ops)
    p = sub.add_parser("fill")
    p.add_argument("--count", type=int, default=100000)
    p.add_argument("--size", type=int, default=65536)
    p.add_argument("--tag", default="f")
    p.set_defaults(fn=cmd_fill)
    p = sub.add_parser("anon")
    p.set_defaults(fn=cmd_anon)
    p = sub.add_parser("try")
    p.add_argument("--size", type=int, default=1024)
    p.add_argument("--tag", default="f")
    p.add_argument("--delete-index", type=int, default=0)
    p.set_defaults(fn=cmd_try)
    p = sub.add_parser("delfill")
    p.add_argument("--count", type=int, default=50)
    p.add_argument("--tag", default="f")
    p.set_defaults(fn=cmd_delfill)
    p = sub.add_parser("watch")
    p.add_argument("--seconds", type=float, default=60)
    p.add_argument("--interval", type=float, default=0.25)
    p.add_argument("--timeout", type=float, default=15)
    p.set_defaults(fn=cmd_watch)
    p = sub.add_parser("ipcheck")
    p.add_argument("--allowed", default="203.0.113.0/24")
    p.add_argument("--spoof", default="203.0.113.5")
    p.add_argument("--direct", action="append", default=[], help="node endpoint, for example node0:9000")
    p.set_defaults(fn=cmd_ipcheck)
    p = sub.add_parser("load")
    p.add_argument("--seconds", type=float, default=30)
    p.add_argument("--threads", type=int, default=8)
    p.add_argument("--writes", type=int, default=30)
    p.add_argument("--keepalive", action="store_true")
    p.add_argument("--table", action="store_true")
    p.set_defaults(fn=cmd_load)
    args = ap.parse_args()
    return int(args.fn(args))


if __name__ == "__main__":
    sys.exit(main())
