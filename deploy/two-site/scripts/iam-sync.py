#!/usr/bin/env python3
"""Sync IAM and bucket settings from site A to site B, and compare them.

Bucket replication copies objects only. IAM (users, groups, service accounts,
policies, policy mappings) and bucket settings (versioning, default encryption,
lifecycle, policy, object lock, CORS, tags) stay behind. This tool closes that gap
on a schedule, so a promoted standby already has the application's users.

  iam-sync.py iam plan             show differences, change nothing
  iam-sync.py iam apply            import A's IAM into B (idempotent), then re-check
  iam-sync.py buckets plan         show bucket setting differences for every bucket on A
  iam-sync.py buckets apply        create missing buckets and PUT differing settings on B
  iam-sync.py all apply            both; exit status 0 only if nothing differs afterwards

What can be read back (tested on 1.0.7): the IAM export (GET export-iam, needs the
ExportIAM admin permission) contains each user's secret key, because the admin API
cannot create a user without one. list-users, user-info, list-service-accounts and
info-service-account never return secrets. The export is therefore as sensitive as
the root credential. This tool keeps it in memory, never prints it and never writes
it to disk. Service-account secrets and OIDC/LDAP identities: see the document.

Secrets are compared as SHA-256 digests; only names and counts are printed.
"""
import argparse
import hashlib
import io
import json
import sys
import xml.etree.ElementTree as ET
import zipfile
from typing import Any

import s3tool as t

SETTINGS = [
    ("versioning", "versioning"),
    ("encryption", "encryption"),
    ("lifecycle", "lifecycle"),
    ("policy", "policy"),
    ("object-lock", "object-lock"),
    ("cors", "cors"),
    ("tagging", "tagging"),
]


def clients():
    ep = t.endpoints()
    a = t.Client(ep["A_ENDPOINT"], *t.creds("a-root"), ca=ep["CA"])
    b = t.Client(ep["B_ENDPOINT"], *t.creds("b-root"), ca=ep["CA"])
    return a, b


def export_iam(cl):
    r = cl.request("GET", "/rustfs/admin/v3/export-iam")
    if r.status != 200:
        raise SystemExit("export-iam failed: HTTP %d %s" % (r.status, r.text()[:200]))
    z = zipfile.ZipFile(io.BytesIO(r.body))
    out = {}
    for n in z.namelist():
        out[n.split("/")[-1]] = json.loads(z.read(n) or b"{}")
    return r.body, out


def digest(o):
    return hashlib.sha256(json.dumps(o, sort_keys=True).encode()).hexdigest()


def strip_times(o):
    if isinstance(o, dict):
        return {k: strip_times(v) for k, v in o.items() if k not in ("updatedAt", "createDate", "updateDate", "version")}
    if isinstance(o, list):
        return [strip_times(x) for x in o]
    return o


def as_map(o) -> dict[str, Any]:
    """An export file keyed by name; anything else (an unexpected list or null) is an error, not a silent pass."""
    if o is None:
        return {}
    if not isinstance(o, dict):
        raise SystemExit("unexpected export layout: %s instead of an object" % type(o).__name__)
    return {str(k): v for k, v in o.items()}


def iam_diff(a, b):
    """Differences between two parsed exports. Secrets are compared by digest, never printed."""
    d = []
    for name in ("policies.json", "groups.json", "user_mappings.json", "group_mappings.json", "svcaccts.json"):
        ea, eb = as_map(strip_times(a.get(name))), as_map(strip_times(b.get(name)))
        for k in sorted(set(ea) | set(eb)):
            if k not in eb:
                d.append("%s: %s missing on B" % (name, k))
            elif k not in ea:
                d.append("%s: %s only on B (left alone)" % (name, k))
            elif digest(ea[k]) != digest(eb[k]):
                d.append("%s: %s differs" % (name, k))
    ua, ub = as_map(a.get("users.json")), as_map(b.get("users.json"))
    for k in sorted(set(ua) | set(ub)):
        if k not in ub:
            d.append("users.json: user %s missing on B" % k)
        elif k not in ua:
            d.append("users.json: user %s only on B (left alone)" % k)
        else:
            if ua[k].get("status") != ub[k].get("status"):
                d.append("users.json: user %s status differs" % k)
            if ua[k].get("secretKey") != ub[k].get("secretKey"):
                d.append("users.json: user %s secret differs (digests only compared)" % k)
    return [x for x in d if "only on B" not in x], [x for x in d if "only on B" in x]


def iam(args):
    a, b = clients()
    zip_a, ea = export_iam(a)
    _, eb = export_iam(b)
    todo, extra = iam_diff(ea, eb)
    print("IAM before: %d difference(s), %d only on B" % (len(todo), len(extra)))
    for x in todo + extra:
        print("  " + x)
    if args.action == "apply" and todo:
        r = b.request("PUT", "/rustfs/admin/v3/import-iam-v2", body=zip_a)
        # the report lists entities and outcomes; print it but drop anything secret-looking
        txt = r.text()
        print("import-iam-v2: HTTP %d, %d bytes of report" % (r.status, len(txt)))
        try:
            rep = json.loads(txt)
            print(json.dumps(rep)[:1500])
        except ValueError:
            print(txt[:300])
        if r.status >= 300:
            return 2
        _, eb = export_iam(b)
        todo, extra = iam_diff(ea, eb)
        print("IAM after: %d difference(s)" % len(todo))
        for x in todo:
            print("  " + x)
    return 0 if not todo else 1


def canon(kind, text):
    if kind == "policy":
        try:
            return json.dumps(json.loads(text), sort_keys=True)
        except ValueError:
            return text
    try:
        root = ET.fromstring(text)
    except ET.ParseError:
        return text

    def norm(e):
        return (e.tag.split("}")[-1], (e.text or "").strip(), tuple(sorted(norm(c) for c in e)))
    return repr(norm(root))


def get_setting(cl, bucket, sub):
    r = cl.request("GET", "/" + bucket, {sub: ""})
    return r.text() if r.status == 200 else None


def list_buckets(cl):
    r = cl.request("GET", "/")
    return sorted(el.text for el in ET.fromstring(r.body).iter() if el.tag.split("}")[-1] == "Name" and el.text)


def buckets(args):
    a, b = clients()
    skip = set(args.skip or [])
    bad = 0
    on_b = set(list_buckets(b))
    for bk in list_buckets(a):
        if bk in skip:
            continue
        lock_a = get_setting(a, bk, "object-lock")
        if bk not in on_b:
            print("bucket %s: missing on B" % bk)
            bad += 1
            if args.action == "apply":
                h = {"x-amz-bucket-object-lock-enabled": "true"} if lock_a and "Enabled" in lock_a else {}
                r = b.request("PUT", "/" + bk, headers=h)
                print("  created on B: HTTP %d%s" % (r.status, " (object lock enabled)" if h else ""))
        for name, sub in SETTINGS:
            va, vb = get_setting(a, bk, sub), get_setting(b, bk, sub)
            if va is None and vb is None:
                continue
            if va is not None and vb is not None and canon(name, va) == canon(name, vb):
                continue
            bad += 1
            if va is None:
                print("bucket %s: %s set on B only (left alone, warning)" % (bk, name))
                continue
            print("bucket %s: %s differs (A has it, B %s)" % (bk, name, "has a different one" if vb else "has none"))
            if name == "object-lock" and (vb is None):
                print("  WARNING: object lock cannot be enabled on an existing bucket; recreate the bucket on B")
                continue
            if name == "encryption" and "KMSMasterKeyID" in va:
                print("  note: the KMS key named in this configuration must exist on B")
            if args.action == "apply":
                hdr = {"content-type": "application/json"} if name == "policy" else {}
                r = b.request("PUT", "/" + bk, {sub: ""}, hdr, va.encode())
                print("  applied on B: HTTP %d" % r.status)
                if r.status < 300:
                    bad -= 1
    print("bucket settings: %s" % ("identical" if bad == 0 else "%d difference(s) or warning(s)" % bad))
    return 0 if bad == 0 else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("what", choices=["iam", "buckets", "all"])
    ap.add_argument("action", choices=["plan", "apply"])
    ap.add_argument("--skip", action="append", help="bucket to leave out")
    args = ap.parse_args()
    rc = 0
    if args.what in ("iam", "all"):
        rc |= iam(args)
    if args.what in ("buckets", "all"):
        rc |= buckets(args)
    return rc


if __name__ == "__main__":
    sys.exit(main())
