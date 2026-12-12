"""TLS checks against the storage endpoint, trusting only the private CA.

  tlsprobe.py fp                 print the leaf certificate fingerprint the endpoint presents
  tlsprobe.py loop SECONDS       HeadBucket every 100 ms as the restricted user; count failures and fingerprint changes
  tlsprobe.py wrongca            a client without the CA must fail the handshake

Environment: S3_HOST, S3_PORT (default 9000), S3_CA_FILE, and for loop: S3_BUCKET, APP_ENV.
"""
from __future__ import annotations

import hashlib
import os
import socket
import ssl
import sys
import time

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

HOST = os.environ.get("S3_HOST", "rustfs")
PORT = int(os.environ.get("S3_PORT", "9000"))


def fingerprint(ca: str | None) -> str:
    ctx = ssl.create_default_context(cafile=ca) if ca else ssl.create_default_context()
    with socket.create_connection((HOST, PORT), timeout=5) as raw, ctx.wrap_socket(raw, server_hostname=HOST) as tls:
        der = tls.getpeercert(binary_form=True) or b""
        return hashlib.sha256(der).hexdigest()[:16] + f" ({tls.version()})"


def main() -> int:
    ca = os.environ.get("S3_CA_FILE")
    cmd = sys.argv[1]
    if cmd == "fp":
        print(fingerprint(ca))
    elif cmd == "wrongca":
        try:
            fingerprint(None)
            print("FAIL handshake succeeded without the private CA")
            return 1
        except ssl.SSLError as e:
            print("PASS handshake refused without the CA:", type(e).__name__, str(e)[:80])
    elif cmd == "loop":
        env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
        c = Client(f"https://{HOST}:{PORT}", env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], ca or "", timeout=5)
        end = time.monotonic() + float(sys.argv[2])
        ok = bad = 0
        last = ""
        changes: list[str] = []
        fails: list[str] = []
        t_next_fp = 0.0
        while time.monotonic() < end:
            try:
                s = c.request("HEAD", f"/{os.environ['S3_BUCKET']}").status
                why = str(s)
            except OSError as e:
                s = 0
                why = type(e).__name__
            if s == 200:
                ok += 1
            else:
                bad += 1
                fails.append(f"{time.strftime('%H:%M:%S')} {why}")
            if time.monotonic() >= t_next_fp:
                t_next_fp = time.monotonic() + 1
                try:
                    fp = fingerprint(ca)
                except OSError:
                    fp = "error"
                if fp != last:
                    changes.append(f"{time.strftime('%H:%M:%S')} {fp}")
                    last = fp
            time.sleep(0.1)
        print(f"requests ok={ok} failed={bad}; fingerprints seen: {changes}")
        if fails:
            print("failures:", fails)
        return 0 if bad == 0 else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
