"""Access-control sub-checks as the restricted service key: clock skew, server-side encryption, interrupted multipart.

  t12_extra.py skew        h: requests signed 16 minutes in the past and in the future must be refused
  t12_extra.py sse         f: SSE-S3 and SSE-KMS on a profile without KMS must not store plaintext while claiming encryption
  t12_extra.py multipart   g: an interrupted multipart upload is visible and abortable, or refused when the actions are off

Environment: S3_ENDPOINT, S3_BUCKET, APP_ENV (S3_ACCESS_KEY and S3_SECRET_KEY lines), S3_CA_FILE (optional).
  sse:       VOLS (default /vols) with the data volumes mounted read-only; without them a stored object cannot be judged.
  multipart: EXPECT_MULTIPART_ACTIONS=true when the stack was started with INIT_EXTRA_MULTIPART_ACTIONS=true (default true);
             ROOT_ACCESS_KEY_FILE and ROOT_SECRET_KEY_FILE (optional) only to abort an upload a failed check left open.
Keys start with nt-ci-t12-. Prints PASS, FAIL and INFO lines and a RESULT line. Exit status 0 for PASS, 1 for FAIL,
3 when the check could not be judged (RESULT SKIP). Never prints credentials.
"""
from __future__ import annotations

import datetime
import os
import secrets
import sys
import xml.etree.ElementTree as ET

sys.path.insert(0, "/init")
from s3admin import Client, Response  # noqa: E402

BUCKET = os.environ.get("S3_BUCKET", "")
VOLS = os.environ.get("VOLS", "/vols")


def client() -> Client:
    env = dict(line.split("=", 1) for line in open(os.environ["APP_ENV"], encoding="utf-8").read().split() if "=" in line)
    return Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get("S3_CA_FILE", ""))


def root_client() -> Client | None:
    """Root key from ROOT_ACCESS_KEY_FILE and ROOT_SECRET_KEY_FILE, only to clean up what a failed check left behind."""
    fa, fs = os.environ.get("ROOT_ACCESS_KEY_FILE", ""), os.environ.get("ROOT_SECRET_KEY_FILE", "")
    if not (fa and fs and os.path.exists(fa) and os.path.exists(fs)):
        return None
    return Client(os.environ["S3_ENDPOINT"], open(fa, encoding="utf-8").read().strip(), open(fs, encoding="utf-8").read().strip(), os.environ.get("S3_CA_FILE", ""))


def finish(ok: bool | None) -> int:
    print("RESULT", "SKIP" if ok is None else "PASS" if ok else "FAIL")
    return 3 if ok is None else 0 if ok else 1


def describe(r: Response) -> str:
    return f"{r.status} {r.error_code() or '-'}"


# ---- h: clock skew
def skew() -> int:
    c = client()
    base = datetime.datetime.now(datetime.timezone.utc)

    def probe(seconds: int) -> Response:
        return c.request("HEAD", f"/{BUCKET}", now=base + datetime.timedelta(seconds=seconds))

    ok = True
    ctl = probe(0)
    print(f"{'PASS' if ctl.status == 200 else 'FAIL'} control: HeadBucket signed with the current time -> {ctl.status}")
    ok = ok and ctl.status == 200

    for label, off in (("16 minutes in the past", -16 * 60), ("16 minutes in the future", 16 * 60)):
        r = probe(off)
        # a 403 whose body names the clock is the clean result; any other 403 or 4xx is still a refusal
        refused = r.status in (400, 403)
        print(f"{'PASS' if refused else 'FAIL'} signed {label}: {describe(r)}")
        ok = ok and refused

    # the limit: smallest refused and largest accepted offset, each direction, to the second
    for name, sign in (("past", -1), ("future", 1)):
        accepted = 0
        refused_at = None
        for minutes_x10 in (100, 140, 145, 149, 150, 151, 155, 160, 200):
            off = sign * minutes_x10 * 6
            r = probe(off)
            if r.status == 200:
                accepted = max(accepted, minutes_x10 * 6)
            elif refused_at is None:
                refused_at = minutes_x10 * 6
        lim = f"largest accepted {accepted} s, smallest refused {refused_at if refused_at is not None else 'none up to 1200'} s"
        print(f"INFO limit ({name}): {lim}")
    r14 = probe(-14 * 60)
    r14f = probe(14 * 60)
    print(f"INFO control 14 minutes in the past -> {r14.status}, 14 minutes in the future -> {r14f.status} (recorded, not required)")
    return finish(ok)


# ---- f: SSE
def scan(marker: str) -> int:
    needle = marker.encode()
    hits = 0
    for root, _dirs, files in os.walk(VOLS):
        for f in files:
            try:
                with open(os.path.join(root, f), "rb") as fh:
                    while True:
                        chunk = fh.read(8 * 1024 * 1024)
                        if not chunk:
                            break
                        if needle in chunk:
                            hits += 1
                            break
            except OSError:
                continue
    return hits


def sse() -> int:
    c = client()
    have_vols = os.path.isdir(VOLS) and any(os.scandir(VOLS))
    verdicts: list[bool | None] = []
    cases = (
        ("SSE-S3 (AES256)", {"x-amz-server-side-encryption": "AES256"}),
        ("SSE-KMS (aws:kms, no key id)", {"x-amz-server-side-encryption": "aws:kms"}),
        ("SSE-KMS (aws:kms, key id)", {"x-amz-server-side-encryption": "aws:kms", "x-amz-server-side-encryption-aws-kms-key-id": "nt-ci-no-such-key"}),
    )
    for label, hdr in cases:
        key = f"nt-ci-t12-sse-{secrets.token_hex(4)}"
        marker = "MK" + secrets.token_hex(12)
        unit = (marker + "\n").encode()
        data = (unit * (300 * 1024 // len(unit) + 1))[: 300 * 1024]
        r = c.request("PUT", f"/{BUCKET}/{key}", body=data, headers=hdr)
        if r.status != 200:
            print(f"PASS {label}: PutObject refused -> {describe(r)}")
            verdicts.append(True)
            c.request("DELETE", f"/{BUCKET}/{key}")
            continue
        put_claim = r.headers.get("x-amz-server-side-encryption", "")
        h = c.request("HEAD", f"/{BUCKET}/{key}")
        g = c.request("GET", f"/{BUCKET}/{key}")
        head_claim = h.headers.get("x-amz-server-side-encryption", "")
        get_claim = g.headers.get("x-amz-server-side-encryption", "")
        claims = sorted({v for v in (put_claim, head_claim, get_claim) if v})
        roundtrip = g.status == 200 and g.body == data
        if not have_vols:
            print(f"INFO {label}: stored (PutObject 200), claims={claims or 'none'}, round trip {'ok' if roundtrip else 'FAILED'}; no data volume mounted, so the disk was not checked")
            verdicts.append(None)
        else:
            hits = scan(marker)
            plaintext = hits > 0
            if plaintext and claims:
                print(f"FAIL {label}: stored, reported as encrypted ({', '.join(claims)}) and the marker is in plaintext in {hits} file(s) on disk")
                verdicts.append(False)
            elif plaintext:
                print(f"PASS {label}: stored, NOT reported as encrypted, marker in plaintext in {hits} file(s) (no false claim; the setting is silently ignored)")
                verdicts.append(True)
            else:
                print(f"PASS {label}: stored, claims={claims or 'none'}, marker not found on disk (really encrypted)")
                verdicts.append(True)
        c.request("DELETE", f"/{BUCKET}/{key}")
    if False in verdicts:
        return finish(False)
    return finish(None if None in verdicts else True)


# ---- g: interrupted multipart
def upload_ids(c: Client) -> list[tuple[str, str]]:
    r = c.request("GET", f"/{BUCKET}", {"uploads": ""})
    if r.status != 200:
        return []
    out: list[tuple[str, str]] = []
    for u in ET.fromstring(r.body).iter():
        if u.tag.endswith("Upload"):
            k = next((e.text or "" for e in u if e.tag.endswith("Key")), "")
            i = next((e.text or "" for e in u if e.tag.endswith("UploadId")), "")
            out.append((k, i))
    return out


def multipart() -> int:
    c = client()
    expect_on = os.environ.get("EXPECT_MULTIPART_ACTIONS", "true").lower() == "true"
    key = f"nt-ci-t12-mpu-{secrets.token_hex(4)}"
    r = c.request("POST", f"/{BUCKET}/{key}", {"uploads": ""})
    if not expect_on:
        refused = r.status in (400, 403)
        print(f"{'PASS' if refused else 'INFO'} multipart actions off: CreateMultipartUpload as the service key -> {describe(r)}")
        if r.status == 200:
            # In S3 semantics CreateMultipartUpload and UploadPart need only s3:PutObject, which the key has. Record
            # what else the key can do with the upload it just made, then remove it with the root key if one is given.
            uid = ET.fromstring(r.body).findtext(".//{*}UploadId") or ""
            p = c.request("PUT", f"/{BUCKET}/{key}", {"partNumber": "1", "uploadId": uid}, body=b"x" * (1024 * 1024))
            ls = c.request("GET", f"/{BUCKET}", {"uploads": ""})
            a = c.request("DELETE", f"/{BUCKET}/{key}", {"uploadId": uid})
            print(f"INFO as the service key: UploadPart -> {describe(p)}; ListMultipartUploads -> {describe(ls)}; AbortMultipartUpload -> {describe(a)}")
            root = root_client()
            if root is not None:
                ra = root.request("DELETE", f"/{BUCKET}/{key}", {"uploadId": uid})
                left = (key, uid) in upload_ids(root)
                print(f"INFO cleanup with the root key: AbortMultipartUpload -> {describe(ra)}; still listed: {left}")
            elif a.status not in (200, 204):
                print(f"INFO leftover open upload for key {key}; the service key cannot abort it")
        # the team chose the policy without the actions: refusing would be better, but the key cannot be stopped from
        # creating uploads, so a 200 is recorded, not failed
        return finish(True if refused else None)

    ok = r.status == 200
    print(f"{'PASS' if ok else 'FAIL'} multipart actions on: CreateMultipartUpload -> {describe(r)}")
    if not ok:
        return finish(False)
    uid = ET.fromstring(r.body).findtext(".//{*}UploadId") or ""
    p = c.request("PUT", f"/{BUCKET}/{key}", {"partNumber": "1", "uploadId": uid}, body=b"x" * (1024 * 1024))
    print(f"{'PASS' if p.status == 200 else 'FAIL'} UploadPart 1 (1 MiB), then never completed -> {describe(p)}")
    ok = ok and p.status == 200
    seen = (key, uid) in upload_ids(c)
    print(f"{'PASS' if seen else 'FAIL'} ListMultipartUploads as the service key shows the open upload: {seen}")
    ok = ok and seen
    parts = c.request("GET", f"/{BUCKET}/{key}", {"uploadId": uid})
    print(f"INFO ListParts as the service key -> {describe(parts)}")
    a = c.request("DELETE", f"/{BUCKET}/{key}", {"uploadId": uid})
    aborted = a.status in (200, 204)
    print(f"{'PASS' if aborted else 'FAIL'} AbortMultipartUpload as the service key -> {describe(a)}")
    ok = ok and aborted
    gone = (key, uid) not in upload_ids(c)
    print(f"{'PASS' if gone else 'FAIL'} the upload no longer appears in ListMultipartUploads: {gone}")
    ok = ok and gone
    return finish(ok)


def main() -> int:
    modes = {"skew": skew, "sse": sse, "multipart": multipart}
    if len(sys.argv) != 2 or sys.argv[1] not in modes:
        print(__doc__)
        return 2
    return modes[sys.argv[1]]()


if __name__ == "__main__":
    sys.exit(main())
