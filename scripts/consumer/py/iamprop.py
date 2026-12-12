"""Measure how long an IAM change takes to become visible on the other nodes of a cluster.

Each trial uses a fresh user and a policy limited to the application bucket. The change is made on the first
node through the admin API (signed, root credentials); the other nodes are polled directly with the user's own
credentials (HeadBucket) every 50 ms until the expected answer appears. Times start when the admin call returns.

  iamprop.py TRIALS

Environment: NODES (comma list of node URLs, the first one takes the changes), S3_BUCKET, POLICY_NAME,
ROOT_ACCESS_KEY_FILE, ROOT_SECRET_KEY_FILE, S3_CA_FILE (optional), MAXWAIT seconds (default 400).
Users are named nt-ci-iam-<id> and removed at the end.
"""
from __future__ import annotations

import os
import secrets
import statistics
import sys
import threading
import time
from collections.abc import Callable

sys.path.insert(0, "/init")
from s3admin import Client, Response  # noqa: E402

NODES = os.environ["NODES"].split(",")
BUCKET = os.environ["S3_BUCKET"]
POLICY = os.environ["POLICY_NAME"]
CA = os.environ.get("S3_CA_FILE", "")
MAXWAIT = float(os.environ.get("MAXWAIT", "400"))


def rd(n: str) -> str:
    return open(os.environ[n], encoding="utf-8").read().strip()


def wait_visible(url: str, ak: str, sk: str, allowed: bool, t0: float, out: dict[str, float], lock: threading.Lock) -> None:
    c = Client(url, ak, sk, CA, timeout=5)
    while time.monotonic() - t0 < MAXWAIT:
        try:
            st = c.request("HEAD", f"/{BUCKET}").status
        except OSError:
            st = 0
        if (st == 200) == allowed and st != 0:
            with lock:
                out[url] = time.monotonic() - t0
            return
        time.sleep(0.05)
    with lock:
        out[url] = float("inf")


def main() -> int:
    trials = int(sys.argv[1])
    root = Client(NODES[0], rd("ROOT_ACCESS_KEY_FILE"), rd("ROOT_SECRET_KEY_FILE"), CA)
    results: dict[str, list[float]] = {"create+attach": [], "detach": [], "attach": [], "disable": [], "delete": []}
    for i in range(trials):
        ak = f"nt-ci-iam-{secrets.token_hex(4)}"
        sk = secrets.token_hex(12)

        def step(op: str, call: Callable[[], Response], allowed: bool) -> None:
            r = call()
            if r.status != 200:
                print(f"trial {i} {op}: admin call failed {r.status}")
                results[op].append(float("inf"))
                return
            t0 = time.monotonic()
            out: dict[str, float] = {}
            lock = threading.Lock()
            ths = [threading.Thread(target=wait_visible, args=(u, ak, sk, allowed, t0, out, lock)) for u in NODES[1:]]
            for t in ths:
                t.start()
            for t in ths:
                t.join()
            results[op].append(max(out.values()))

        def mk() -> Response:
            a = root.admin("PUT", "add-user", {"accessKey": ak}, {"secretKey": sk, "status": "enabled"})
            return a if a.status != 200 else root.admin("PUT", "set-user-or-group-policy", {"policyName": POLICY, "userOrGroup": ak, "isGroup": "false"})

        step("create+attach", mk, True)
        step("detach", lambda: root.admin("PUT", "set-user-or-group-policy", {"policyName": "", "userOrGroup": ak, "isGroup": "false"}), False)
        step("attach", lambda: root.admin("PUT", "set-user-or-group-policy", {"policyName": POLICY, "userOrGroup": ak, "isGroup": "false"}), True)
        step("disable", lambda: root.admin("PUT", "set-user-status", {"accessKey": ak, "status": "disabled"}), False)
        step("delete", lambda: root.admin("DELETE", "remove-user", {"accessKey": ak}), False)
        print(f"trial {i + 1}/{trials}: " + " ".join(f"{k}={v[-1]:.2f}s" for k, v in results.items()), flush=True)
    print("SUMMARY (seconds until the slowest of the other nodes saw the change)")
    for op, vals in results.items():
        fin = sorted(v for v in vals if v != float("inf"))
        never = len(vals) - len(fin)
        if fin:
            q = lambda p: fin[min(len(fin) - 1, int(p * len(fin)))]  # noqa: E731
            print(f"{op}: n={len(vals)} never={never} min={fin[0]:.2f} median={statistics.median(fin):.2f} p90={q(0.9):.2f} max={fin[-1]:.2f}")
        else:
            print(f"{op}: n={len(vals)} never={never}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
