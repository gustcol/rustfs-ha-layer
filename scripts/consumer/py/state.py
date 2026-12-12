"""Root-side state manipulation for the init tests.

  state.py preexisting   user bound to a different, wider policy of the same name plus a second policy
  state.py public        bucket policy granting anonymous read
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
