#!/usr/bin/env python3
"""SSE replication matrix: write encrypted objects on A, see what B holds and can read.

Usage: sse_test.py BUCKET KEY_ON_A [paused]
Needs the bucket wired A -> B and a KMS on each site (compose.kms-*.yml).
"""
import base64
import hashlib
import json
import os
import secrets
import sys
import time

import s3tool as t

BUCKET = sys.argv[1]
KEY_A = sys.argv[2]
ep = t.endpoints()
A = t.Client(ep["A_ENDPOINT"], *t.creds("a-root"), ca=ep["CA"])
B = t.Client(ep["B_ENDPOINT"], *t.creds("b-root"), ca=ep["CA"])

ssec_key = secrets.token_bytes(32)
ssec_h = {
    "x-amz-server-side-encryption-customer-algorithm": "AES256",
    "x-amz-server-side-encryption-customer-key": base64.b64encode(ssec_key).decode(),
    "x-amz-server-side-encryption-customer-key-MD5": base64.b64encode(hashlib.md5(ssec_key).digest()).decode(),  # noqa: S324
}
S3H = {"x-amz-server-side-encryption": "AES256"}
KMSH = {"x-amz-server-side-encryption": "aws:kms", "x-amz-server-side-encryption-aws-kms-key-id": KEY_A}
KMSDEF = {"x-amz-server-side-encryption": "aws:kms"}
MB = 1024 * 1024

CASES = [
    ("plain", 1024, {}, False),
    ("sse-s3", 1024, S3H, False),
    ("sse-s3-20MB-multipart", 20 * MB, S3H, True),
    ("sse-kms-named-key", 1024, KMSH, False),
    ("sse-kms-20MB-multipart", 20 * MB, KMSH, True),
    ("sse-kms-no-key-id", 1024, KMSDEF, False),
    ("bucket-default-kms", 1024, {}, False),
    ("sse-c", 1024, ssec_h, False),
    ("sse-c-20MB-multipart", 20 * MB, ssec_h, True),
]


def put(name, size, hdr, mp):
    key = "sse/" + name
    if mp:
        r, sha = t.multipart_put(A, BUCKET, key, size, 8 * MB, key, extra=hdr)
    else:
        body = t.make_body(size, key)
        sha = hashlib.sha256(body).hexdigest()
        r = t.put_object(A, BUCKET, key, body, extra=hdr)
    return key, sha, r


def wait_visible(key, vid, hdr, timeout):
    t0 = time.time()
    last = None
    while time.time() - t0 < timeout:
        h = t.head(B, BUCKET, key, vid or None, hdr)
        last = h.status
        if h.status == 200:
            return time.time() - t0, h
        time.sleep(0.5)
    return None, last


def status_on_a(key, vid, timeout=5):
    t0 = time.time()
    st = None
    while time.time() - t0 < timeout:
        h = t.head(A, BUCKET, key, vid or None, {k: v for k, v in {}.items()})
        st = h.headers.get("x-amz-replication-status", "(none)")
        if st in ("COMPLETED", "FAILED"):
            break
        time.sleep(0.5)
    return st


def run(paused=False):
    rows = []
    wait = 20 if paused else 60
    for name, size, hdr, mp in CASES:
        key, sha, r = put(name, size, hdr, mp)
        row = {"case": name, "put_status": r.status}
        if r.status >= 300:
            row["put_error"] = r.text()[:200]
            rows.append(row)
            continue
        vid = r.headers.get("x-amz-version-id")
        ha = t.head(A, BUCKET, key, vid, hdr if "customer" in "".join(hdr) else None)
        row["a_sse"] = ha.headers.get("x-amz-server-side-encryption") or ha.headers.get("x-amz-server-side-encryption-customer-algorithm")
        row["a_kms_key"] = ha.headers.get("x-amz-server-side-encryption-aws-kms-key-id")
        bh = ssec_h if hdr is ssec_h else None
        dt, h = wait_visible(key, vid, bh, wait)
        if dt is None:
            row["on_b"] = "not within %ds (last HTTP %s)" % (wait, h)
        else:
            row["on_b_after_s"] = round(dt, 2)
            row["b_sse"] = h.headers.get("x-amz-server-side-encryption") or h.headers.get("x-amz-server-side-encryption-customer-algorithm")
            row["b_kms_key"] = h.headers.get("x-amz-server-side-encryption-aws-kms-key-id")
            row["b_repl_status"] = h.headers.get("x-amz-replication-status")
            st, got, sz, _ = t.get_sha(B, BUCKET, key, vid, bh)
            row["b_read"] = "ok, content identical" if (st == 200 and got == sha) else "HTTP %s %s" % (st, "content differs" if st == 200 else "")
            if bh:
                st2, _, _, _ = t.get_sha(B, BUCKET, key, vid)
                row["b_read_without_customer_key"] = st2
        row["a_status"] = status_on_a(key, vid, 5 if dt is not None else 2)
        rows.append(row)
        print(json.dumps(row), flush=True)
    return rows


if __name__ == "__main__":
    if len(sys.argv) > 3 and sys.argv[3] == "default-on":
        pass
    run(len(sys.argv) > 3 and sys.argv[3] == "paused")
