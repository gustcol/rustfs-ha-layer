"""One-shot, idempotent init: bucket, restricted policy, service user, public-access refusal.

Environment:
  S3_ENDPOINT                    endpoint, default http://rustfs:9000
  S3_CA_FILE                     CA bundle for an https endpoint (optional)
  BUCKET                         bucket to create
  POLICY_NAME                    name of the IAM policy (default app-<BUCKET>)
  ROOT_ACCESS_KEY_FILE, ROOT_SECRET_KEY_FILE   root credentials (files)
  APP_ACCESS_KEY_FILE, APP_SECRET_KEY_FILE     credentials of the service user (files)
  INIT_EXTRA_MULTIPART_ACTIONS   "true" (the default) adds the three multipart management actions to the policy, so the
                                 service key can list and abort its own uploads; "false" leaves them out
  INIT_READY_TIMEOUT             seconds to wait for the endpoint (default 120)
  INIT_VERIFY_TIMEOUT            seconds to wait until the service user works (default 180)
  INIT_REQUIRE_NO_BUCKET_POLICY  default "true": any bucket policy fails (the profile uses IAM alone).
                                 "false" tolerates a bucket policy that policycheck.py can show is private;
                                 anything it cannot show private still fails

Exit codes: 0 converged, 1 failure, 2 the bucket is public, or has a policy not provably private.
Secrets are read from files and never printed.
"""
from __future__ import annotations

import json
import os
import re
import sys
import time
import uuid
from typing import Any

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from policycheck import text_problems  # noqa: E402
from s3admin import Client  # noqa: E402

BASE_ACTIONS = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
MULTIPART_ACTIONS = ["s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
MULTIPART_BUCKET_ACTIONS = ["s3:ListBucketMultipartUploads"]


def log(msg: str) -> None:
    print(f"init: {msg}", flush=True)


def read_secret(env_name: str) -> str:
    path = os.environ.get(env_name, "")
    if not path:
        raise SystemExit(f"init: FAIL {env_name} is not set")
    with open(path, encoding="utf-8") as fh:
        value = fh.read().strip()
    if not value:
        raise SystemExit(f"init: FAIL {path} is empty")
    return value


def build_policy(bucket: str, extra_multipart: bool) -> dict[str, Any]:
    object_actions = list(BASE_ACTIONS)
    bucket_actions = ["s3:ListBucket"]
    if extra_multipart:
        object_actions += MULTIPART_ACTIONS
        bucket_actions += MULTIPART_BUCKET_ACTIONS
    return {
        "Version": "2012-10-17",
        "Statement": [
            {"Effect": "Allow", "Action": object_actions, "Resource": [f"arn:aws:s3:::{bucket}/*"]},
            {"Effect": "Allow", "Action": bucket_actions, "Resource": [f"arn:aws:s3:::{bucket}"]},
            # The application never needs STS. AssumeRole is otherwise open to any authenticated key (deny-only
            # evaluation), and the tokens it issues are signed with the root secret (GHSA-m77q-r63m-pj89).
            {"Effect": "Deny", "Action": ["sts:*"], "Resource": ["*"]},
        ],
    }


def normalize(policy: Any) -> str:
    """Order-insensitive form of a policy document, for comparison."""
    def lst(v: Any) -> list[str]:
        return sorted(v) if isinstance(v, list) else [v]

    stmts = []
    for s in policy.get("Statement", []):
        stmts.append({"Effect": s.get("Effect"), "Action": lst(s.get("Action", [])), "Resource": lst(s.get("Resource", []))})
    stmts.sort(key=lambda s: json.dumps(s, sort_keys=True))
    return json.dumps({"Version": policy.get("Version"), "Statement": stmts}, sort_keys=True)


def main() -> int:
    endpoint = os.environ.get("S3_ENDPOINT", "http://rustfs:9000")
    ca = os.environ.get("S3_CA_FILE", "")
    bucket = os.environ.get("BUCKET", "")
    if not re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", bucket):
        log("FAIL BUCKET is missing or not a valid bucket name")
        return 1
    policy_name = os.environ.get("POLICY_NAME") or f"app-{bucket}"
    extra = os.environ.get("INIT_EXTRA_MULTIPART_ACTIONS", "true").lower() == "true"
    ready_timeout = float(os.environ.get("INIT_READY_TIMEOUT", "120"))
    verify_timeout = float(os.environ.get("INIT_VERIFY_TIMEOUT", "180"))
    require_no_policy = os.environ.get("INIT_REQUIRE_NO_BUCKET_POLICY", "true").lower() == "true"

    root_ak = read_secret("ROOT_ACCESS_KEY_FILE")
    root_sk = read_secret("ROOT_SECRET_KEY_FILE")
    app_ak = read_secret("APP_ACCESS_KEY_FILE")
    app_sk = read_secret("APP_SECRET_KEY_FILE")
    if "rustfsadmin" in (root_ak, root_sk):
        log("FAIL the root credentials are the upstream default (rustfsadmin)")
        return 1
    if app_ak == root_ak:
        log("FAIL the service user must not use the root access key")
        return 1
    if len(app_sk) < 8:
        log("FAIL the service user secret is shorter than 8 characters")
        return 1

    root = Client(endpoint, root_ak, root_sk, ca)
    if not root.wait_ready(ready_timeout):
        log(f"FAIL {endpoint} did not answer /health/ready within {ready_timeout:.0f} s")
        return 1
    log("endpoint ready")

    # 1. bucket
    head = root.request("HEAD", f"/{bucket}")
    if head.status == 200:
        log(f"bucket {bucket}: exists")
    elif head.status == 404:
        r = root.request("PUT", f"/{bucket}")
        if r.status != 200:
            log(f"FAIL create bucket {bucket}: HTTP {r.status} {r.error_code()}")
            return 1
        log(f"bucket {bucket}: created")
    else:
        log(f"FAIL head bucket {bucket}: HTTP {head.status} (root credentials rejected?)")
        return 1

    # 2. policy
    wanted = build_policy(bucket, extra)
    cur = root.admin("GET", "info-canned-policy", {"name": policy_name})
    state = "created"
    if cur.status == 200:
        try:
            have = json.loads(cur.text).get("policy", {})
        except ValueError:
            have = {}
        state = "unchanged" if normalize(have) == normalize(wanted) else "updated"
    r = root.admin("PUT", "add-canned-policy", {"name": policy_name}, wanted)
    if r.status != 200:
        log(f"FAIL add policy {policy_name}: HTTP {r.status} {r.text[:200]}")
        return 1
    back = root.admin("GET", "info-canned-policy", {"name": policy_name})
    try:
        stored = json.loads(back.text).get("policy", {})
    except ValueError:
        stored = {}
    if back.status != 200 or normalize(stored) != normalize(wanted):
        log(f"FAIL policy {policy_name} read back differs from the wanted document")
        return 1
    log(f"policy {policy_name}: {state}")

    # 3. user and attachment. add-user with an existing key resets its secret and status.
    r = root.admin("PUT", "add-user", {"accessKey": app_ak}, {"secretKey": app_sk, "status": "enabled"})
    if r.status != 200:
        log(f"FAIL add user: HTTP {r.status} {r.text[:200]}")
        return 1
    r = root.admin("PUT", "set-user-or-group-policy", {"policyName": policy_name, "userOrGroup": app_ak, "isGroup": "false"})
    if r.status != 200:
        log(f"FAIL attach policy: HTTP {r.status} {r.text[:200]}")
        return 1
    ui = root.admin("GET", "user-info", {"accessKey": app_ak})
    try:
        info = json.loads(ui.text)
    except ValueError:
        info = {}
    if info.get("status") != "enabled" or info.get("policyName") != policy_name:
        log(f"FAIL user state after attach: status={info.get('status')} policy={info.get('policyName')}")
        return 1
    log("service user: enabled, only the application policy attached")

    # 4. public access checks (before the user check, so a public bucket fails fast)
    anon = Client(endpoint, "", "", ca)
    lst = anon.request("GET", f"/{bucket}", {"list-type": "2", "max-keys": "1"}, anonymous=True)
    if lst.status != 403:
        log(f"FAIL anonymous listing of {bucket} answered HTTP {lst.status}, expected 403: the bucket is public")
        return 2
    probe = f"nt-init-probe-{uuid.uuid4().hex}"
    got = anon.request("GET", f"/{bucket}/{probe}", anonymous=True)
    if got.status != 403:
        log(f"FAIL anonymous GetObject of a missing key answered HTTP {got.status}, expected 403: anonymous read is allowed")
        return 2
    put = anon.request("PUT", f"/{bucket}/{probe}-put", body=b"nt-init-probe", anonymous=True)
    if put.status != 403:
        if put.status < 300:
            root.request("DELETE", f"/{bucket}/{probe}-put")
        log(f"FAIL anonymous PutObject answered HTTP {put.status}, expected 403: anonymous write is allowed")
        return 2
    pol = root.request("GET", f"/{bucket}", {"policy": ""})
    if pol.status == 200:
        problems = text_problems(pol.text)
        if problems:
            log(f"FAIL bucket {bucket} has a bucket policy that is not provably private: {'; '.join(problems[:3])}")
            return 2
        if require_no_policy:
            log(f"FAIL bucket {bucket} has a bucket policy and INIT_REQUIRE_NO_BUCKET_POLICY is true (the profile uses IAM alone)")
            return 2
        log(f"WARN bucket {bucket} has a bucket policy (private); the profile expects IAM alone")
    elif pol.error_code() == "NoSuchBucketPolicy" or pol.status == 404:
        log("no bucket policy")
    else:
        log(f"FAIL could not read the bucket policy: HTTP {pol.status} {pol.error_code()}")
        return 1
    log("bucket is not anonymously readable or writable")

    # 5. the service user works through this endpoint (other nodes may need a moment to learn it)
    app = Client(endpoint, app_ak, app_sk, ca)
    deadline = time.monotonic() + verify_timeout
    last = 0
    while True:
        last = app.request("HEAD", f"/{bucket}").status
        if last == 200:
            break
        if time.monotonic() > deadline:
            log(f"FAIL service user HeadBucket still answers HTTP {last} after {verify_timeout:.0f} s")
            return 1
        time.sleep(1)
    log("service user can HeadBucket")
    log("OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
