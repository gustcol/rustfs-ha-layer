"""Root-side state manipulation for the init tests.

  state.py preexisting   user bound to a different, wider policy of the same name plus a second policy
  state.py public        bucket policy granting anonymous read
  state.py shape NAME    put a bucket policy of a given shape (see SHAPES); NAME private is a named, non-wildcard principal
  state.py unpublic      remove the bucket policy
  state.py mkbucket|rmbucket NAME   create or delete a bucket as root
  state.py show          print policy documents and user info (no secrets)
Environment: S3_ENDPOINT, BUCKET, POLICY_NAME, ROOT_*_FILE, APP_ACCESS_KEY_FILE
"""
from __future__ import annotations

import json
import os
import sys

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402


ARN = "arn:aws:iam::123456789012:user/someone"


def _stmt(**kw: object) -> dict[str, object]:
    base: dict[str, object] = {"Effect": "Allow", "Principal": "*", "Action": ["s3:GetObject"], "Resource": ["arn:aws:s3:::BUCKET/*"]}
    base.update(kw)
    return base


SHAPES: dict[str, object] = {
    "single-object": _stmt(),
    "aws-star": [_stmt(Principal={"AWS": "*"})],
    "aws-star-list": [_stmt(Principal={"AWS": ["*"]})],
    "wildcard-arn": [_stmt(Principal={"AWS": "arn:aws:iam::*:root"})],
    "effect-lower": [_stmt(Effect="allow")],
    "not-principal": [{"Effect": "Allow", "NotPrincipal": {"AWS": ARN}, "Action": ["s3:GetObject"], "Resource": ["arn:aws:s3:::BUCKET/*"]}],
    "private": [_stmt(Principal={"AWS": ARN})],
}


def rd(name: str) -> str:
    with open(os.environ[name], encoding="utf-8") as fh:
        return fh.read().strip()


def main() -> int:
    bucket = os.environ["BUCKET"]
    pname = os.environ.get("POLICY_NAME") or f"app-{bucket}"
    c = Client(os.environ["S3_ENDPOINT"], rd("ROOT_ACCESS_KEY_FILE"), rd("ROOT_SECRET_KEY_FILE"), os.environ.get("S3_CA_FILE", ""))
    app = rd("APP_ACCESS_KEY_FILE")
    cmd = sys.argv[1]
    if cmd == "preexisting":
        wide = {"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Action": ["s3:*"], "Resource": ["arn:aws:s3:::*"]}]}
        print("policy", c.admin("PUT", "add-canned-policy", {"name": pname}, wide).status)
        print("extra", c.admin("PUT", "add-canned-policy", {"name": "old-extra"}, wide).status)
        print("attach", c.admin("PUT", "set-user-or-group-policy", {"policyName": f"{pname},old-extra", "userOrGroup": app, "isGroup": "false"}).status)
        print("disable", c.admin("PUT", "set-user-status", {"accessKey": app, "status": "disabled"}).status)
    elif cmd == "public":
        doc = {"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Principal": "*", "Action": ["s3:GetObject"], "Resource": [f"arn:aws:s3:::{bucket}/*"]}]}
        print("put bucket policy", c.request("PUT", f"/{bucket}", {"policy": ""}, json.dumps(doc).encode()).status)
    elif cmd == "shape":
        body = json.dumps({"Version": "2012-10-17", "Statement": SHAPES[sys.argv[2]]}).replace("BUCKET", bucket)
        print("put bucket policy", sys.argv[2], c.request("PUT", f"/{bucket}", {"policy": ""}, body.encode()).status)
    elif cmd == "unpublic":
        print("delete bucket policy", c.request("DELETE", f"/{bucket}", {"policy": ""}).status)
    elif cmd == "mkbucket":
        print("create", sys.argv[2], c.request("PUT", f"/{sys.argv[2]}").status)
    elif cmd == "rmbucket":
        print("delete", sys.argv[2], c.request("DELETE", f"/{sys.argv[2]}").status)
    elif cmd == "show":
        print("policy", c.admin("GET", "info-canned-policy", {"name": pname}).text)
        print("user", c.admin("GET", "user-info", {"accessKey": app}).text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
