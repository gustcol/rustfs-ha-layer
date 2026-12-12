#!/usr/bin/env python3
"""Find which actions of the replication-target policy the A -> B replication needs.

For each action, the policy attached to a dedicated destination user is replaced
by the full policy minus that action, and a small workload (single PUT, multipart
PUT, tagged PUT plus tag update, delete marker, version delete) is replicated.
The result per action is OK or the first thing that went wrong.

Runs on the host that has both sites' credentials. Uses its own bucket pair so it
does not disturb other tests. The destination user is the b-app credential.
"""
import json
import sys
import time

import s3tool as t

BUCKET = sys.argv[1] if len(sys.argv) > 1 else "twosite-lp"
POLICY_FILE = sys.argv[2] if len(sys.argv) > 2 else "compose/policies/replication-target.json"
WAIT = float(sys.argv[3]) if len(sys.argv) > 3 else 30.0
ONLY = sys.argv[4].split(",") if len(sys.argv) > 4 else None

ep = t.endpoints()
ca = ep["CA"]
A = t.Client(ep["A_ENDPOINT"], *t.creds("a-root"), ca=ca)
B = t.Client(ep["B_ENDPOINT"], *t.creds("b-root"), ca=ca)
RELAY = "https://%s:%s" % (sys.argv[5] if len(sys.argv) > 5 else "172.30.200.1", sys.argv[6] if len(sys.argv) > 6 else "39421")


def set_policy(actions):
    doc = json.load(open(POLICY_FILE))
    doc["Statement"][0]["Action"] = actions
    body = json.dumps(doc).replace("__BUCKET__", BUCKET)
    r = B.request("PUT", "/rustfs/admin/v3/add-canned-policy", {"name": "twosite-lp"},
                  {"content-type": "application/json"}, body.encode())
    assert r.status == 200, r.text()


def versioned_bucket(cl):
    cl.request("PUT", "/" + BUCKET)
    cl.request("PUT", "/" + BUCKET, {"versioning": ""},
               body=b'<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>Enabled</Status></VersioningConfiguration>')


def wipe(cl):
    """Remove replication config, targets, all versions and the bucket (same logic as s3tool wipebucket)."""
    cl.request("DELETE", "/" + BUCKET, {"replication": ""})
    r = cl.request("GET", "/rustfs/admin/v3/list-remote-targets", {"bucket": BUCKET})
    try:
        for tg in json.loads(r.text()) or []:
            cl.request("DELETE", "/rustfs/admin/v3/remove-remote-target", {"bucket": BUCKET, "arn": tg["arn"]})
    except (ValueError, TypeError, KeyError):
        pass
    try:
        for it in t.list_versions(cl, BUCKET):
            cl.request("DELETE", "/%s/%s" % (BUCKET, it["Key"]), {"versionId": it["VersionId"]})
    except RuntimeError:
        pass
    cl.request("DELETE", "/" + BUCKET)


def setup():
    wipe(A)
    wipe(B)
    versioned_bucket(A)
    versioned_bucket(B)
    # user and target
    ak, sk = t.creds("b-app")
    r = B.request("PUT", "/rustfs/admin/v3/add-user", {"accessKey": ak},
                  {"content-type": "application/json"}, json.dumps({"secretKey": sk, "status": "enabled"}).encode())
    assert r.status == 200, r.text()
    set_policy(json.load(open(POLICY_FILE))["Statement"][0]["Action"])
    r = B.request("PUT", "/rustfs/admin/v3/set-user-or-group-policy",
                  {"policyName": "twosite-lp", "userOrGroup": ak, "isGroup": "false"})
    assert r.status == 200, r.text()
    u = RELAY.split("://")[1]
    host, port = u.split(":")
    body = {"sourcebucket": BUCKET, "endpoint": "%s:%s" % (host, port), "credentials": {"accessKey": ak, "secretKey": sk},
            "targetbucket": BUCKET, "secure": True, "type": "replication", "region": t.REGION,
            "caCertPem": open(ca).read()}
    r = A.request("PUT", "/rustfs/admin/v3/set-remote-target", {"bucket": BUCKET},
                  {"content-type": "application/json"}, json.dumps(body).encode())
    assert r.status == 200, r.text()
    arn = r.text().strip('"')
    xml = ("<ReplicationConfiguration><Role>{a}</Role><Rule><ID>lp</ID><Status>Enabled</Status><Priority>1</Priority>"
           "<DeleteMarkerReplication><Status>Enabled</Status></DeleteMarkerReplication>"
           "<DeleteReplication><Status>Enabled</Status></DeleteReplication><Filter><Prefix></Prefix></Filter>"
           "<Destination><Bucket>{a}</Bucket></Destination></Rule></ReplicationConfiguration>").format(a=arn)
    r = A.request("PUT", "/" + BUCKET, {"replication": ""}, body=xml.encode())
    assert r.status == 200, r.text()
    return arn


def workload(tag):
    p = "lp/%s/" % tag
    t.put_object(A, BUCKET, p + "small", t.make_body(2048, p))
    r, _ = t.multipart_put(A, BUCKET, p + "multipart", 20 * 1024 * 1024, 8 * 1024 * 1024, p)
    r2 = t.put_object(A, BUCKET, p + "tagged", b"tagged", tags="k=v1")
    vid = r2.headers.get("x-amz-version-id")
    xml = "<Tagging><TagSet><Tag><Key>k</Key><Value>v2</Value></Tag></TagSet></Tagging>"
    A.request("PUT", "/%s/%stagged" % (BUCKET, p), {"tagging": "", "versionId": vid}, body=xml.encode())
    t.put_object(A, BUCKET, p + "marker", b"x")
    A.request("DELETE", "/%s/%smarker" % (BUCKET, p))
    r3 = t.put_object(A, BUCKET, p + "purge", b"y")
    A.request("DELETE", "/%s/%spurge" % (BUCKET, p), {"versionId": r3.headers.get("x-amz-version-id")})
    return p


def evaluate(p):
    deadline = time.time() + WAIT
    last = None
    while time.time() < deadline:
        sv = t.list_versions(A, BUCKET, p)
        dv = t.list_versions(B, BUCKET, p)
        si = {(i["Key"], i.get("VersionId")) for i in sv}
        di = {(i["Key"], i.get("VersionId")) for i in dv}
        tags_ok = True
        try:
            ta = t.cl_tags(A, BUCKET, p + "tagged", [i for i in sv if i["Key"] == p + "tagged"][0]["VersionId"])
            tb = t.cl_tags(B, BUCKET, p + "tagged", [i for i in sv if i["Key"] == p + "tagged"][0]["VersionId"])
            tags_ok = ta == tb
        except Exception:  # noqa: BLE001
            tags_ok = False
        last = (len(si - di), len(di - si), tags_ok)
        if si == di and tags_ok:
            return "OK", last
        time.sleep(2)
    return "FAIL", last


def check():
    r = A.request("GET", "/" + BUCKET, {"replication-check": ""})
    try:
        d = json.loads(r.text())
    except ValueError:
        return "check HTTP %d" % r.status
    if d.get("Status") == "OK":
        return "OK"
    bad = [(k, v.get("Error", "")) for tg in d.get("Targets", []) for k, v in tg.get("Phases", {}).items() if v.get("Status") == "FAILED"]
    return "FAILED %s %s" % (bad[:2], d.get("Targets", [{}])[0].get("Error", ""))


def main():
    full = json.load(open(POLICY_FILE))["Statement"][0]["Action"]
    setup()
    results = []
    cases = [("(none removed)", full)] + [(a, [x for x in full if x != a]) for a in full]
    for name, actions in cases:
        if ONLY and name not in ONLY and name != "(none removed)":
            continue
        set_policy(actions)
        time.sleep(1)
        chk = check()
        p = workload("n%02d" % len(results))
        res, last = evaluate(p)
        results.append({"removed": name, "replication_check": chk, "workload": res, "missing_extra_tags": last})
        print(json.dumps(results[-1]), flush=True)
    print(json.dumps({"summary": "done", "cases": len(results)}))


if __name__ == "__main__":
    main()
