"""Traffic for the leak audit: requests that carry unique markers, and the file of patterns to search for afterwards.

  leakgen.py <out-dir>

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV (restricted user), SECRETS_DIR (directory with the credential files, read
only; their values are written to <out-dir>/patterns.json, mode 0600, and never printed), optional S3_CA_FILE, MARKER
(default nt-audit-<random>).

What it sends, all with markers (M is the random part):
  - PutObject whose key, user-metadata name, user-metadata value, content type and body carry markers
  - HeadObject, GetObject, ListObjectsV2 with the marker prefix, DeleteObject (restricted user)
  - a presigned GET (query string signature) and a presigned GET with a tampered signature
  - a request signed with the right access key and a wrong secret (SignatureDoesNotMatch)
  - a request with an unknown access key that carries a marker
  - denied requests: a bucket and key the restricted user may not touch, and an admin API call
  - an anonymous GET and an unsigned GET whose query carries a marker where a signature would be
Exit status 0 when the answers were as expected (200, 403, 403, 403, ...); the audit itself is a search of the logs.
"""
from __future__ import annotations

import datetime
import hashlib
import hmac
import json
import os
import secrets
import sys
from urllib.parse import quote

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def hm(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def enc(v: str) -> str:
    return quote(v, safe="-_.~")


def presign(c: Client, path: str, expires: int = 300) -> tuple[dict[str, str], str]:
    """Query-string SigV4 for a GET. Returns the query parameters (signature included) and the signature."""
    now = datetime.datetime.now(datetime.timezone.utc)
    amz = now.strftime("%Y%m%dT%H%M%SZ")
    day = now.strftime("%Y%m%d")
    scope = f"{day}/{c.region}/s3/aws4_request"
    q = {
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256",
        "X-Amz-Credential": f"{c.access}/{scope}",
        "X-Amz-Date": amz,
        "X-Amz-Expires": str(expires),
        "X-Amz-SignedHeaders": "host",
    }
    cq = "&".join(f"{enc(k)}={enc(v)}" for k, v in sorted(q.items()))
    canonical = "\n".join(["GET", quote(path, safe="/~"), cq, f"host:{c.host_header}\n", "host", "UNSIGNED-PAYLOAD"])
    sts = "\n".join(["AWS4-HMAC-SHA256", amz, scope, sha(canonical.encode())])
    k = hm(("AWS4" + c.secret).encode(), day)
    for part in (c.region, "s3", "aws4_request"):
        k = hm(k, part)
    sig = hmac.new(k, sts.encode(), hashlib.sha256).hexdigest()
    q["X-Amz-Signature"] = sig
    return q, sig


def main() -> int:
    out = sys.argv[1]
    endpoint = os.environ["S3_ENDPOINT"]
    bucket = os.environ["S3_BUCKET"]
    ca = os.environ.get("S3_CA_FILE", "")
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    ak, sk = env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"]
    r8 = secrets.token_hex(5)
    m = os.environ.get("MARKER") or f"nt-audit-{r8}"
    mk = {
        "key": f"{m}-key",
        "metaname": f"{m}-metaname",
        "metavalue": f"{m}-metavalue",
        "ctype": f"{m}-ctype",
        "body": f"{m}-body",
        "denied_bucket": f"{m}-deniedbucket",
        "denied_key": f"{m}-deniedkey",
        "bad_access_key": f"{m}-badak",
        "wrong_secret": f"{m}-wrongsecret",
        "unsigned_signature": f"{m}-fakesig",
        "tampered_signature": f"{m}-tamper",
        "user_agent": f"{m}-agent",
        "anon_key": f"{m}-anon",
    }
    c = Client(endpoint, ak, sk, ca)
    ok = True

    def expect(label: str, got: int, want: tuple[int, ...]) -> None:
        nonlocal ok
        good = got in want
        ok = ok and good
        print(f"{'ok  ' if good else 'FAIL'} {label}: {got} (want {'/'.join(map(str, want))})")

    key = f"{mk['key']}/doc-{r8}.xml"
    body = (mk["body"] + " ").encode() * 200
    hdr = {f"x-amz-meta-{mk['metaname']}": mk["metavalue"], "x-amz-meta-tipo": mk["metavalue"], "content-type": f"application/x-{mk['ctype']}", "user-agent": mk["user_agent"]}
    expect("put", c.request("PUT", f"/{bucket}/{key}", body=body, headers=hdr).status, (200,))
    expect("head", c.request("HEAD", f"/{bucket}/{key}", headers={"user-agent": mk["user_agent"]}).status, (200,))
    expect("get", c.request("GET", f"/{bucket}/{key}").status, (200,))
    expect("list", c.request("GET", f"/{bucket}", {"list-type": "2", "prefix": mk["key"]}).status, (200,))
    # presigned GET, then the same with a tampered signature
    q, psig = presign(c, f"/{bucket}/{key}")
    expect("presigned get", c.request("GET", f"/{bucket}/{key}", q, anonymous=True).status, (200,))
    q2 = dict(q)
    q2["X-Amz-Signature"] = mk["tampered_signature"].encode().hex()
    mk["tampered_signature_hex"] = q2["X-Amz-Signature"]
    expect("presigned get, tampered signature", c.request("GET", f"/{bucket}/{key}", q2, anonymous=True).status, (400, 403))
    # right access key, wrong secret: a wrong signature
    bad = Client(endpoint, ak, mk["wrong_secret"], ca)
    expect("wrong signature", bad.request("GET", f"/{bucket}/{key}").status, (403,))
    # unknown access key
    unk = Client(endpoint, mk["bad_access_key"], mk["wrong_secret"], ca)
    expect("unknown access key", unk.request("GET", f"/{bucket}/{key}").status, (403,))
    # denied: other bucket, other key, admin API
    expect("denied bucket get", c.request("GET", f"/{mk['denied_bucket']}/{mk['denied_key']}").status, (403, 404))
    expect("denied bucket put", c.request("PUT", f"/{mk['denied_bucket']}/{mk['denied_key']}", body=b"x").status, (403, 404))
    expect("denied admin", c.admin("GET", "info").status, (403,))
    # anonymous and unsigned with a marker in the query where a signature would be
    expect("anonymous get", c.request("GET", f"/{bucket}/{mk['anon_key']}", anonymous=True).status, (403,))
    q3 = {"X-Amz-Algorithm": "AWS4-HMAC-SHA256", "X-Amz-Signature": mk["unsigned_signature"]}
    expect("unsigned get with marker signature", c.request("GET", f"/{bucket}/{mk['key']}-unsigned", q3, anonymous=True).status, (400, 403))
    # delete
    expect("delete", c.request("DELETE", f"/{bucket}/{key}").status, (200, 204))

    sdir = os.environ["SECRETS_DIR"]

    def secret_file(name: str) -> str:
        try:
            return open(os.path.join(sdir, name), encoding="utf-8").read().strip()
        except OSError:
            return ""

    secret_values = {
        "app_access_key": ak,
        "app_secret_key": sk,
        "root_access_key": secret_file("root_access_key"),
        "root_secret_key": secret_file("root_secret_key"),
        "iam_master_key": secret_file("iam_master_key").splitlines()[0] if secret_file("iam_master_key") else "",
        "presigned_signature": psig,
        "presigned_credential": q["X-Amz-Credential"],
    }
    patterns = {
        "markers": mk,
        "secrets": {k: v for k, v in secret_values.items() if v},
        "literals": ["X-Amz-Signature", "X-Amz-Credential", "X-Amz-Security-Token", "AWS4-HMAC-SHA256"],
    }
    path = os.path.join(out, "patterns.json")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(patterns, f)
    print("RESULT", "PASS" if ok else "FAIL", f"marker={m}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
