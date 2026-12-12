"""Induce the conditions the monitoring has to notice. Keys start with nt-ci-mon-.

  mon_induce.py 4xx N        N requests that answer 403 or 404
  mon_induce.py multipart N  open N multipart uploads and abandon them (the upload ids are written to /w/uploads)
  mon_induce.py abort        abort the uploads recorded by the previous call
  mon_induce.py overwrite    write a 3 MiB object twice (the first copy goes to the trash)
  mon_induce.py fill         write 1 MiB objects until PutObject fails
  mon_induce.py clean        delete the objects this tool wrote
Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV. The restricted user needs the three multipart actions for `abort`.
"""
from __future__ import annotations

import os
import re
import sys

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

B = os.environ["S3_BUCKET"]
env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
c = Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""), timeout=60)
cmd = sys.argv[1]
if cmd == "4xx":
    n = int(sys.argv[2])
    codes: dict[int, int] = {}
    for i in range(n):
        r = c.request("GET", f"/{B}/nt-ci-mon-missing-{i}") if i % 2 else c.request("GET", "/nt-ci-mon-not-my-bucket/x")
        codes[r.status] = codes.get(r.status, 0) + 1
    print("status codes:", codes)
elif cmd == "multipart":
    ids = []
    for i in range(int(sys.argv[2])):
        r = c.request("POST", f"/{B}/nt-ci-mon-mpu-{i}", {"uploads": ""})
        m = re.search(r"<UploadId>([^<]+)</UploadId>", r.text)
        if m:
            c.request("PUT", f"/{B}/nt-ci-mon-mpu-{i}", {"partNumber": "1", "uploadId": m.group(1)}, b"p" * (5 * 1024 * 1024))
            ids.append(f"nt-ci-mon-mpu-{i} {m.group(1)}")
    open("/w/uploads", "w", encoding="utf-8").write("\n".join(ids))
    print("opened", len(ids), "uploads with one 5 MiB part each")
elif cmd == "abort":
    n = 0
    for line in open("/w/uploads", encoding="utf-8").read().split("\n"):
        if line:
            k, u = line.split()
            n += c.request("DELETE", f"/{B}/{k}", {"uploadId": u}).status == 204
    print("aborted", n)
elif cmd == "overwrite":
    for g in (1, 2):
        r = c.request("PUT", f"/{B}/nt-ci-mon-over", body=bytes([g]) * (3 * 1024 * 1024))
        print("PUT", r.status)
elif cmd == "fill":
    n = 0
    while n < 400:
        r = c.request("PUT", f"/{B}/nt-ci-mon-fill-{n:04d}", body=bytes([n % 250]) * (1024 * 1024))
        if r.status != 200:
            print(f"PutObject failed after {n} MiB: HTTP {r.status} {r.error_code()}")
            break
        n += 1
elif cmd == "clean":
    for i in range(400):
        if c.request("DELETE", f"/{B}/nt-ci-mon-fill-{i:04d}").status not in (204, 200):
            pass
    c.request("DELETE", f"/{B}/nt-ci-mon-over")
