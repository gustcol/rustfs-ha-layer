#!/usr/bin/env python3
"""Object Lock replication: retention and legal hold, at write time and changed later.

Usage: lock_test.py BUCKET   (bucket lock-enabled on both sites and wired A -> B)
"""
import datetime
import json
import sys
import time

import s3tool as t

BUCKET = sys.argv[1]
ep = t.endpoints()
A = t.Client(ep["A_ENDPOINT"], *t.creds("a-root"), ca=ep["CA"])
B = t.Client(ep["B_ENDPOINT"], *t.creds("b-root"), ca=ep["CA"])


def iso(delta):
    return (datetime.datetime.now(datetime.timezone.utc) + delta).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def lockhdr(h):
    return {"mode": h.get("x-amz-object-lock-mode"), "until": h.get("x-amz-object-lock-retain-until-date"),
            "hold": h.get("x-amz-object-lock-legal-hold")}


def wait_b(key, vid, timeout=60):
    t0 = time.time()
    while time.time() - t0 < timeout:
        h = t.head(B, BUCKET, key, vid)
        if h.status == 200:
            return h
        time.sleep(0.5)
    return None


def state(label, key, vid):
    a = t.head(A, BUCKET, key, vid)
    b = t.head(B, BUCKET, key, vid)
    ra = lockhdr(a.headers)
    rb = lockhdr(b.headers) if b.status == 200 else "not on B (HTTP %d)" % b.status
    print(json.dumps({"step": label, "key": key, "A": ra, "B": rb, "A_repl_status": a.headers.get("x-amz-replication-status"),
                      "same": ra == rb}), flush=True)


def put(key, hdr):
    r = t.put_object(A, BUCKET, key, t.make_body(2048, key), extra=hdr)
    return r.headers.get("x-amz-version-id"), r


def xml_ret(mode, until):
    return "<Retention><Mode>%s</Mode><RetainUntilDate>%s</RetainUntilDate></Retention>" % (mode, until)


cases = {
    "governance": {"x-amz-object-lock-mode": "GOVERNANCE", "x-amz-object-lock-retain-until-date": iso(datetime.timedelta(days=1))},
    "compliance": {"x-amz-object-lock-mode": "COMPLIANCE", "x-amz-object-lock-retain-until-date": iso(datetime.timedelta(minutes=10))},
    "legal-hold": {"x-amz-object-lock-legal-hold": "ON"},
    "plain": {},
}
vids = {}
for name, hdr in cases.items():
    vid, r = put("lock/" + name, hdr)
    vids[name] = vid
    print(json.dumps({"put": name, "status": r.status, "err": r.text()[:150] if r.status >= 300 else ""}), flush=True)
for name in cases:
    wait_b("lock/" + name, vids[name])
    state("after write", "lock/" + name, vids[name])

# default retention configured on A only
r = A.request("PUT", "/" + BUCKET, {"object-lock": ""}, body=(
    "<ObjectLockConfiguration><ObjectLockEnabled>Enabled</ObjectLockEnabled><Rule><DefaultRetention><Mode>GOVERNANCE</Mode>"
    "<Days>1</Days></DefaultRetention></Rule></ObjectLockConfiguration>").encode())
print(json.dumps({"default retention set on A": r.status}), flush=True)
vid, _ = put("lock/bucket-default", {})
vids["bucket-default"] = vid
wait_b("lock/bucket-default", vid)
state("bucket default retention (set on A only)", "lock/bucket-default", vid)

# changes after replication
r = A.request("PUT", "/%s/lock/governance" % BUCKET, {"retention": "", "versionId": vids["governance"]},
              body=xml_ret("GOVERNANCE", iso(datetime.timedelta(days=3))).encode())
print(json.dumps({"extend governance retention to 3 days on A": r.status}), flush=True)
r = A.request("PUT", "/%s/lock/plain" % BUCKET, {"legal-hold": "", "versionId": vids["plain"]},
              body=b"<LegalHold><Status>ON</Status></LegalHold>")
print(json.dumps({"legal hold ON for the plain object on A": r.status}), flush=True)
r = A.request("PUT", "/%s/lock/legal-hold" % BUCKET, {"legal-hold": "", "versionId": vids["legal-hold"]},
              body=b"<LegalHold><Status>OFF</Status></LegalHold>")
print(json.dumps({"legal hold OFF for the held object on A": r.status}), flush=True)
time.sleep(45)
for name in ("governance", "plain", "legal-hold"):
    state("45 s after the change", "lock/" + name, vids[name])

# deletes
r = A.request("DELETE", "/%s/lock/compliance" % BUCKET, {"versionId": vids["compliance"]})
print(json.dumps({"A: delete COMPLIANCE-locked version": r.status, "msg": r.text()[:120]}), flush=True)
r = A.request("DELETE", "/%s/lock/governance" % BUCKET, {"versionId": vids["governance"]})
print(json.dumps({"A: delete GOVERNANCE-locked version, no bypass": r.status, "msg": r.text()[:120]}), flush=True)
r = A.request("DELETE", "/%s/lock/governance" % BUCKET, {"versionId": vids["governance"]},
              {"x-amz-bypass-governance-retention": "true"})
print(json.dumps({"A: delete GOVERNANCE-locked version with bypass": r.status}), flush=True)
r = A.request("DELETE", "/%s/lock/legal-hold" % BUCKET)
print(json.dumps({"A: delete (marker) on the formerly held key": r.status}), flush=True)
time.sleep(45)
for name in ("governance", "compliance", "legal-hold"):
    a = t.head(A, BUCKET, "lock/" + name, vids[name])
    b = t.head(B, BUCKET, "lock/" + name, vids[name])
    print(json.dumps({"after deletes, version %s" % name: {"A": a.status, "B": b.status}}), flush=True)
va = [(v["Key"], v["type"]) for v in t.list_versions(A, BUCKET, "lock/")]
vb = [(v["Key"], v["type"]) for v in t.list_versions(B, BUCKET, "lock/")]
print(json.dumps({"A version list == B version list": sorted(va) == sorted(vb), "A": len(va), "B": len(vb)}))
