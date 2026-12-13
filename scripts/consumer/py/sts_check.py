"""The restricted service key must not be able to use STS.

  sts_check.py

Sends a SigV4 (service "sts") POST Action=AssumeRole to the S3 endpoint as the application key. The answer must be
403 AccessDenied. A 200 means the key can mint temporary credentials, which are signed with the root secret
(GHSA-m77q-r63m-pj89). A control request signed the same way for S3 (HeadBucket) must succeed, so a refusal caused
by a bad signature or a wrong key cannot pass for the policy denial. The issued credentials, if any, are never printed.

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV (S3_ACCESS_KEY and S3_SECRET_KEY lines), S3_CA_FILE (optional).
Prints PASS or FAIL lines and a RESULT line; exit status 1 on failure.
"""
from __future__ import annotations

import os
import sys

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402


def main() -> int:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    endpoint = os.environ["S3_ENDPOINT"]
    ca = os.environ.get("S3_CA_FILE", "")
    ak, sk = env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"]
    ok = True

    control = Client(endpoint, ak, sk, ca).request("HEAD", f"/{os.environ['S3_BUCKET']}")
    print(f"{'PASS' if control.status == 200 else 'FAIL'} control: signed S3 HeadBucket as the service key -> {control.status}")
    ok = ok and control.status == 200

    body = b"Action=AssumeRole&Version=2011-06-15&RoleSessionName=nt-ci-sts&DurationSeconds=900"
    r = Client(endpoint, ak, sk, ca, service="sts").request(
        "POST", "/", body=body, headers={"content-type": "application/x-www-form-urlencoded"}
    )
    code = r.error_code() if r.status != 200 else "(issued credentials)"
    denied = r.status == 403 and code == "AccessDenied"
    print(f"{'PASS' if denied else 'FAIL'} AssumeRole as the service key -> {r.status} {code}")
    ok = ok and denied
    print("RESULT", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
