"""Can a client choose the source address that an aws:SourceIp policy sees?

  xff.py   (environment below)

Creates a temporary policy that allows GetObject only from an address no container has
(203.0.113.250), a user with only that policy, and one object. Then sends signed GETs as that user
with a client-chosen X-Forwarded-For or Forwarded header (sent unsigned, as a proxy would see it).
Every one must be refused (403, or 400 for a header the server rejects). A control then allows the client's real address and expects 200,
which shows the server does see the real client address on that path.

Targets: ENDPOINT (the address the application uses, normally the proxy) and, if set, NODE_URL (a node
reached directly). With EXPECT_NODE_UNREACHABLE=1 the direct target must not be reachable at all.
Environment: ENDPOINT, BUCKET, ROOT_ACCESS_KEY_FILE, ROOT_SECRET_KEY_FILE, S3_CA_FILE (optional).
Only keys, users and policies named nt-ci-xff* are touched. Prints one PASS or FAIL line per check.
"""
from __future__ import annotations

import json
import os
import secrets
import socket
import sys
import time
from urllib.parse import urlsplit

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

FAKE = "203.0.113.250"
ENDPOINT = os.environ["ENDPOINT"]
NODE_URL = os.environ.get("NODE_URL", "")
BUCKET = os.environ["BUCKET"]
CA = os.environ.get("S3_CA_FILE", "")
KEY = "nt-ci-xff-object"
POLICY = "nt-ci-xff-policy"
fails = 0


def rd(n: str) -> str:
    return open(os.environ[n], encoding="utf-8").read().strip()


def report(name: str, ok: bool, detail: str) -> None:
    global fails
    fails += 0 if ok else 1
    print(f"{'PASS' if ok else 'FAIL'} {name} :: {detail}")


def policy(ip: str) -> dict[str, object]:
    return {
        "Version": "2012-10-17",
        "Statement": [{"Effect": "Allow", "Action": ["s3:GetObject"], "Resource": [f"arn:aws:s3:::{BUCKET}/*"], "Condition": {"IpAddress": {"aws:SourceIp": [f"{ip}/32"]}}}],
    }


def my_address(url: str) -> str:
    host = urlsplit(url).hostname or ""
    port = urlsplit(url).port or 9000
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect((socket.gethostbyname(host), port))
        return str(s.getsockname()[0])
    finally:
        s.close()


def main() -> int:
    root = Client(ENDPOINT, rd("ROOT_ACCESS_KEY_FILE"), rd("ROOT_SECRET_KEY_FILE"), CA)
    ak, sk = "ntcixff" + secrets.token_hex(4), secrets.token_hex(16)
    root.request("PUT", f"/{BUCKET}/{KEY}", body=b"xff")
    root.admin("PUT", "add-canned-policy", {"name": POLICY}, policy(FAKE))
    root.admin("PUT", "add-user", {"accessKey": ak}, {"secretKey": sk, "status": "enabled"})
    root.admin("PUT", "set-user-or-group-policy", {"policyName": POLICY, "userOrGroup": ak, "isGroup": "false"})
    targets = [("proxy-or-endpoint", ENDPOINT)]
    if NODE_URL:
        if os.environ.get("EXPECT_NODE_UNREACHABLE") == "1":
            try:
                socket.create_connection((urlsplit(NODE_URL).hostname or "", urlsplit(NODE_URL).port or 9000), timeout=3).close()
                report("node-unreachable-from-app-network", False, f"{NODE_URL} accepted a connection")
            except OSError as e:
                report("node-unreachable-from-app-network", True, f"{NODE_URL}: {type(e).__name__}")
        else:
            targets.append(("direct-node", NODE_URL))
    try:
        for label, url in targets:
            user = Client(url, ak, sk, CA, timeout=10)
            time.sleep(2)  # the new user and policy need a moment to reach every node (measured: under 0.1 s)
            cases = [("no-header", {}), ("x-forwarded-for", {"X-Forwarded-For": FAKE}), ("forwarded", {"Forwarded": f"for={FAKE}"}), ("x-real-ip", {"X-Real-IP": FAKE})]
            for name, hdrs in cases:
                st = user.request("GET", f"/{BUCKET}/{KEY}", unsigned_headers=hdrs).status
                report(f"{label}.{name}.refused", st in (400, 403), f"HTTP {st}, wanted 403 or 400, never 200 (the policy allows only {FAKE})")
            mine = my_address(url)
            root.admin("PUT", "add-canned-policy", {"name": POLICY}, policy(mine))
            st = 0
            for _ in range(30):
                st = user.request("GET", f"/{BUCKET}/{KEY}").status
                if st == 200:
                    break
                time.sleep(1)
            report(f"{label}.control-real-address-allowed", st == 200, f"HTTP {st}, wanted 200 (policy allows {mine}, the client's own address)")
            root.admin("PUT", "add-canned-policy", {"name": POLICY}, policy(FAKE))
    finally:
        root.admin("DELETE", "remove-user", {"accessKey": ak})
        root.admin("DELETE", "remove-canned-policy", {"name": POLICY})
        root.request("DELETE", f"/{BUCKET}/{KEY}")
    print(f"RESULT {'PASS' if fails == 0 else 'FAIL'}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
