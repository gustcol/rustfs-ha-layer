"""Connect-scan every TCP port of a host on the storage network and probe what answers.

Environment: TARGET (host name), S3_ENDPOINT_BASE (scheme://host, ports are added), APP_ENV (file with S3_ACCESS_KEY/S3_SECRET_KEY)
"""
from __future__ import annotations

import os
import socket
import sys
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402


def probe(port: int) -> int | None:
    s = socket.socket()
    s.settimeout(0.5)
    try:
        s.connect((os.environ["TARGET"], port))
        return port
    except OSError:
        return None
    finally:
        s.close()


def main() -> int:
    host = os.environ["TARGET"]
    with ThreadPoolExecutor(256) as ex:
        open_ports = sorted(p for p in ex.map(probe, range(1, 65536)) if p)
    print(f"{host}: open TCP ports from the storage network: {open_ports}")
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    for port in open_ports:
        base = f"{os.environ.get('SCHEME', 'http')}://{host}:{port}"
        anon = Client(base, ca_file=os.environ.get("S3_CA_FILE", ""))
        app = Client(base, env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""))
        rows = [
            ("anonymous GET /", anon.request("GET", "/", anonymous=True)),
            ("anonymous GET /health/ready", anon.request("GET", "/health/ready", anonymous=True)),
            ("anonymous GET /rustfs/console/index.html", anon.request("GET", "/rustfs/console/index.html", anonymous=True)),
            ("anonymous GET /rustfs/admin/v3/info", anon.request("GET", "/rustfs/admin/v3/info", anonymous=True)),
            ("app user GET /rustfs/admin/v3/list-users", app.admin("GET", "list-users")),
            ("app user GET /rustfs/admin/v3/info", app.admin("GET", "info")),
            ("app user PUT /rustfs/admin/v3/add-user", app.admin("PUT", "add-user", {"accessKey": "nt-ci-x"}, {"secretKey": "abcdefgh12", "status": "enabled"})),
            ("app user GET /minio/admin/v3/info", app.request("GET", "/minio/admin/v3/info")),
            ("anonymous GET /metrics", anon.request("GET", "/metrics", anonymous=True)),
        ]
        for name, r in rows:
            print(f"  :{port} {name} -> {r.status} {r.error_code()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
