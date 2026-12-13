#!/usr/bin/env python3
"""Small SigV4 client for the two-site replication tests (standard library only).

It talks to the S3 API and to the RustFS admin API (/rustfs/admin/v3, plain
JSON bodies) over TLS with a private CA. Credentials are read from files under
$TWOSITE_HOME/creds and are never printed.

Layout under $TWOSITE_HOME (default ~/rustfsha-twosite-20261212):
    etc/endpoints.env          A_ENDPOINT=https://host:port  B_ENDPOINT=...  CA=/path/ca.crt
    creds/<name>.env           ACCESS_KEY=...  SECRET_KEY=...   (mode 600)
"""
import argparse
import concurrent.futures
import csv
import datetime
import hashlib
import hmac
import http.client
import json
import os
import ssl
import sys
import threading
import time
import urllib.parse
import xml.etree.ElementTree as ET

HOME = os.environ.get("TWOSITE_HOME", os.path.expanduser("~/rustfsha-twosite-20261212"))
REGION = os.environ.get("TWOSITE_REGION", "us-east-1")


def load_env(path):
    out = {}
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip().strip('"')
    return out


def endpoints():
    return load_env(os.path.join(HOME, "etc", "endpoints.env"))


def creds(name) -> tuple[str, str]:
    c = load_env(os.path.join(HOME, "creds", name + ".env"))
    return c["ACCESS_KEY"], c["SECRET_KEY"]


def _hmac(key, msg):
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _q(s, safe="~"):
    return urllib.parse.quote(s, safe=safe)


class Resp:
    def __init__(self, status, headers, body, t_send, t_done):
        self.status = status
        self.headers = headers
        self.body = body
        self.t_send = t_send
        self.t_done = t_done

    def text(self):
        return self.body.decode("utf-8", "replace")


class Client:
    """One keep-alive connection; not thread safe (use one per thread)."""

    def __init__(self, endpoint, access_key, secret_key, ca=None, timeout=120):
        u = urllib.parse.urlparse(endpoint)
        if u.hostname is None:
            raise ValueError("endpoint has no host name: %r" % (endpoint,))
        self.scheme = u.scheme
        self.host: str = u.hostname
        self.port = u.port or (443 if u.scheme == "https" else 80)
        self.hosthdr = "%s:%d" % (self.host, self.port)
        self.ak = access_key
        self.sk = secret_key
        self.ca = ca
        self.timeout = timeout
        self.conn: http.client.HTTPConnection | None = None

    def _connect(self) -> http.client.HTTPConnection:
        conn: http.client.HTTPConnection
        if self.scheme == "https":
            ctx = ssl.create_default_context(cafile=self.ca) if self.ca else ssl.create_default_context()
            conn = http.client.HTTPSConnection(self.host, self.port, timeout=self.timeout, context=ctx)
        else:
            conn = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
        self.conn = conn
        return conn

    def close(self):
        if self.conn:
            try:
                self.conn.close()
            finally:
                self.conn = None

    def request(self, method, path, query=None, headers=None, body=b"", stream_sha=None):
        """Send one signed request. path is the raw (unencoded) object path."""
        query = query or {}
        hdrs = {k.lower(): str(v) for k, v in (headers or {}).items()}
        payload_hash = hashlib.sha256(body).hexdigest() if stream_sha is None else stream_sha
        now = datetime.datetime.now(datetime.timezone.utc)
        amzdate = now.strftime("%Y%m%dT%H%M%SZ")
        datestamp = now.strftime("%Y%m%d")
        hdrs["host"] = self.hosthdr
        hdrs["x-amz-date"] = amzdate
        hdrs["x-amz-content-sha256"] = payload_hash
        if body or method in ("PUT", "POST"):
            hdrs["content-length"] = str(len(body))
        canon_uri = _q(path, safe="/~") or "/"
        canon_query = "&".join(
            "%s=%s" % (_q(k), _q(str(v))) for k, v in sorted(query.items(), key=lambda kv: (kv[0], str(kv[1])))
        )
        signed_names = sorted(hdrs)
        canon_headers = "".join("%s:%s\n" % (k, " ".join(hdrs[k].split())) for k in signed_names)
        signed = ";".join(signed_names)
        canon_req = "\n".join([method, canon_uri, canon_query, canon_headers, signed, payload_hash])
        scope = "%s/%s/s3/aws4_request" % (datestamp, REGION)
        sts = "\n".join(["AWS4-HMAC-SHA256", amzdate, scope, hashlib.sha256(canon_req.encode()).hexdigest()])
        k = _hmac(("AWS4" + self.sk).encode(), datestamp)
        k = _hmac(k, REGION)
        k = _hmac(k, "s3")
        k = _hmac(k, "aws4_request")
        sig = hmac.new(k, sts.encode(), hashlib.sha256).hexdigest()
        hdrs["authorization"] = "AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s" % (
            self.ak,
            scope,
            signed,
            sig,
        )
        url = canon_uri + ("?" + canon_query if canon_query else "")
        last_err = None
        for attempt in range(2):
            conn = self.conn if self.conn is not None else self._connect()
            try:
                t_send = time.time()
                conn.request(method, url, body=body if body else None, headers=hdrs)
                r = conn.getresponse()
                data = r.read()
                t_done = time.time()
                rh = {k.lower(): v for k, v in r.getheaders()}
                if rh.get("connection", "").lower() == "close":
                    self.close()
                return Resp(r.status, rh, data, t_send, t_done)
            except (http.client.HTTPException, ConnectionError, OSError) as exc:
                last_err = exc
                self.close()
                if attempt == 1:
                    raise
        if last_err is None:  # pragma: no cover
            raise RuntimeError("request failed without an exception")
        raise last_err  # pragma: no cover


def make_client(site, cred="root", endpoint=None):
    ep = endpoints()
    url = endpoint or ep[site.upper() + "_ENDPOINT"]
    ak, sk = creds("%s-%s" % (site, cred)) if cred != "shared" else creds(site)
    return Client(url, ak, sk, ca=ep.get("CA"))


def client_for(args):
    ep = endpoints()
    url = args.endpoint or ep[args.site.upper() + "_ENDPOINT"]
    cname = args.cred if "-" in args.cred else "%s-%s" % (args.site, args.cred)
    ak, sk = creds(cname)
    return Client(url, ak, sk, ca=ep.get("CA"))


# ---------------------------------------------------------------- helpers

def strip_ns(tag):
    return tag.split("}")[-1]


def parse_versions(xml_bytes):
    root = ET.fromstring(xml_bytes)
    items = []
    meta = {"truncated": False, "next_key": None, "next_vid": None}
    for el in root:
        t = strip_ns(el.tag)
        if t in ("Version", "DeleteMarker"):
            d = {"type": t}
            for c in el:
                d[strip_ns(c.tag)] = c.text or ""
            items.append(d)
        elif t == "IsTruncated":
            meta["truncated"] = (el.text or "").lower() == "true"
        elif t == "NextKeyMarker":
            meta["next_key"] = el.text
        elif t == "NextVersionIdMarker":
            meta["next_vid"] = el.text
    return items, meta


def list_versions(cl, bucket, prefix=""):
    out = []
    km = vm = None
    while True:
        q = {"versions": "", "max-keys": "1000"}
        if prefix:
            q["prefix"] = prefix
        if km:
            q["key-marker"] = km
        if vm:
            q["version-id-marker"] = vm
        r = cl.request("GET", "/" + bucket, q)
        if r.status != 200:
            raise RuntimeError("list versions failed: %d %s" % (r.status, r.text()[:300]))
        items, meta = parse_versions(r.body)
        out.extend(items)
        if not meta["truncated"]:
            return out
        km, vm = meta["next_key"], meta["next_vid"]


def list_keys(cl, bucket, prefix=""):
    """ListObjectsV2, returns {key: etag}."""
    out = {}
    token = None
    while True:
        q = {"list-type": "2", "max-keys": "1000"}
        if prefix:
            q["prefix"] = prefix
        if token:
            q["continuation-token"] = token
        r = cl.request("GET", "/" + bucket, q)
        if r.status != 200:
            raise RuntimeError("list failed: %d %s" % (r.status, r.text()[:300]))
        root = ET.fromstring(r.body)
        token = None
        for el in root:
            t = strip_ns(el.tag)
            if t == "Contents":
                d = {strip_ns(c.tag): c.text for c in el}
                out[d["Key"]] = d.get("ETag", "")
            elif t == "NextContinuationToken":
                token = el.text
        if not token:
            return out


def make_body(size, seed):
    """Deterministic pseudo-random bytes so large objects need no storage."""
    out = bytearray()
    counter = 0
    while len(out) < size:
        out += hashlib.sha256(("%s:%d" % (seed, counter)).encode()).digest()
        counter += 1
    return bytes(out[:size])


def put_object(cl, bucket, key, body, meta=None, ctype=None, tags=None, extra=None):
    h = dict(extra or {})
    if ctype:
        h["content-type"] = ctype
    for k, v in (meta or {}).items():
        h["x-amz-meta-" + k] = v
    if tags:
        h["x-amz-tagging"] = tags
    r = cl.request("PUT", "/%s/%s" % (bucket, key), headers=h, body=body)
    return r


def multipart_put(cl, bucket, key, total, part_size, seed, meta=None, ctype=None, extra=None):
    h = dict(extra or {})
    part_h = {k: v for k, v in h.items() if "customer" in k}
    if ctype:
        h["content-type"] = ctype
    for k, v in (meta or {}).items():
        h["x-amz-meta-" + k] = v
    path = "/%s/%s" % (bucket, key)
    r = cl.request("POST", path, {"uploads": ""}, headers=h)
    if r.status != 200:
        raise RuntimeError("initiate failed: %d %s" % (r.status, r.text()[:300]))
    uid = [c.text for c in ET.fromstring(r.body) if strip_ns(c.tag) == "UploadId"][0]
    etags = []
    sha = hashlib.sha256()
    done = 0
    n = 1
    while done < total:
        chunk = min(part_size, total - done)
        data = make_body(chunk, "%s:%d" % (seed, n))
        sha.update(data)
        pr = cl.request("PUT", path, {"partNumber": str(n), "uploadId": uid}, part_h, body=data)
        if pr.status != 200:
            raise RuntimeError("upload part %d failed: %d %s" % (n, pr.status, pr.text()[:300]))
        etags.append(pr.headers["etag"])
        done += chunk
        n += 1
    xml = "<CompleteMultipartUpload>%s</CompleteMultipartUpload>" % "".join(
        "<Part><PartNumber>%d</PartNumber><ETag>%s</ETag></Part>" % (i + 1, e) for i, e in enumerate(etags)
    )
    cr = cl.request("POST", path, {"uploadId": uid}, body=xml.encode())
    return cr, sha.hexdigest()


def get_sha(cl, bucket, key, version_id=None, extra=None):
    """GET and return (status, sha256 hex, size, headers)."""
    q = {"versionId": version_id} if version_id else {}
    r = cl.request("GET", "/%s/%s" % (bucket, key), q, extra or {})
    return r.status, hashlib.sha256(r.body).hexdigest(), len(r.body), r.headers


def head(cl, bucket, key, version_id=None, extra=None):
    q = {"versionId": version_id} if version_id else {}
    return cl.request("HEAD", "/%s/%s" % (bucket, key), q, extra or {})


def append_manifest(path, row, lock=threading.Lock()):
    with lock:
        new = not os.path.exists(path) or os.path.getsize(path) == 0
        with open(path, "a", newline="", encoding="utf-8") as fh:
            w = csv.writer(fh)
            if new:
                w.writerow(["key", "version_id", "sha256", "size", "t_ack_epoch", "op"])
            w.writerow(row)
            fh.flush()
            os.fsync(fh.fileno())


def read_manifest(path):
    with open(path, newline="", encoding="utf-8") as fh:
        return list(csv.DictReader(fh))


def pct(vals, p):
    if not vals:
        return None
    s = sorted(vals)
    k = (len(s) - 1) * p / 100.0
    f = int(k)
    c = min(f + 1, len(s) - 1)
    return s[f] + (s[c] - s[f]) * (k - f)


def summarize(vals):
    if not vals:
        return {"n": 0}

    def q(p):
        v = pct(vals, p)
        return round(v if v is not None else 0.0, 3)

    return {
        "n": len(vals),
        "min": round(min(vals), 3),
        "p50": q(50),
        "p90": q(90),
        "p95": q(95),
        "p99": q(99),
        "max": round(max(vals), 3),
        "mean": round(sum(vals) / len(vals), 3),
    }


# ---------------------------------------------------------------- commands

def cmd_raw(args):
    cl = client_for(args)
    path, _, qs = args.path.partition("?")
    query = dict(urllib.parse.parse_qsl(qs, keep_blank_values=True))
    body = b""
    if args.json is not None:
        body = args.json.encode() if args.json != "-" else sys.stdin.buffer.read()
    elif args.body_file:
        with open(args.body_file, "rb") as fh:
            body = fh.read()
    hdrs = dict(h.split(":", 1) for h in (args.header or []))
    r = cl.request(args.method, path, query, hdrs, body)
    if args.out:
        fd = os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(r.body)
        print("HTTP %d, %d bytes written to %s" % (r.status, len(r.body), args.out))
        return 0 if r.status < 400 else 1
    if args.status_only:
        print(r.status)
    else:
        sys.stdout.write("HTTP %d\n" % r.status)
        if args.headers:
            for k, v in sorted(r.headers.items()):
                sys.stdout.write("%s: %s\n" % (k, v))
        sys.stdout.write(r.text() + "\n")
    return 0 if r.status < 400 else 1


def admin_call(cl, method, path, query=None, body=None):
    data = json.dumps(body).encode() if body is not None else b""
    hdrs = {"content-type": "application/json"} if body is not None else {}
    return cl.request(method, path, query or {}, hdrs, data)


def cmd_adduser(args):
    """Create (or update) an IAM user on SITE whose credentials come from a creds file."""
    cl = client_for(args)
    ak, sk = creds(args.user_creds)
    r = admin_call(cl, "PUT", "/rustfs/admin/v3/add-user", {"accessKey": ak},
                   {"secretKey": sk, "status": "enabled"})
    print(json.dumps({"status": r.status, "body": r.text()[:300], "t_done": r.t_done}))
    return 0 if r.status < 300 else 1


def cmd_addpolicy(args):
    cl = client_for(args)
    with open(args.policy_file, encoding="utf-8") as fh:
        doc = fh.read().replace("__BUCKET__", args.bucket_name or "")
    r = cl.request("PUT", "/rustfs/admin/v3/add-canned-policy", {"name": args.name},
                   {"content-type": "application/json"}, doc.encode())
    print(json.dumps({"status": r.status, "body": r.text()[:300]}))
    return 0 if r.status < 300 else 1


def cmd_attach(args):
    cl = client_for(args)
    ak, _ = creds(args.user_creds)
    r = cl.request("PUT", "/rustfs/admin/v3/set-user-or-group-policy",
                   {"policyName": args.name, "userOrGroup": ak, "isGroup": "false"})
    print(json.dumps({"status": r.status, "body": r.text()[:300]}))
    return 0 if r.status < 300 else 1


def cmd_settarget(args):
    """Register a replication target for BUCKET on SITE pointing at an endpoint,
    using the credentials in --target-creds. Prints the ARN."""
    cl = client_for(args)
    ak, sk = creds(args.target_creds)
    u = urllib.parse.urlparse(args.target_endpoint)
    body = {
        "sourcebucket": args.bucket,
        "endpoint": "%s:%d" % (u.hostname, u.port),
        "credentials": {"accessKey": ak, "secretKey": sk},
        "targetbucket": args.target_bucket or args.bucket,
        "secure": u.scheme == "https",
        "type": "replication",
        "region": REGION,
        "replicationSync": False,
        "healthCheckDuration": args.health_seconds,
    }
    if u.scheme == "https":
        with open(endpoints()["CA"], encoding="utf-8") as fh:
            body["caCertPem"] = fh.read()
    r = admin_call(cl, "PUT", "/rustfs/admin/v3/set-remote-target", {"bucket": args.bucket}, body)
    out = {"status": r.status, "body": r.text().strip('"')[:400]}
    print(json.dumps(out))
    return 0 if r.status < 300 else 1


def cmd_listtargets(args):
    cl = client_for(args)
    r = cl.request("GET", "/rustfs/admin/v3/list-remote-targets", {"bucket": args.bucket})
    try:
        data = json.loads(r.text())
    except ValueError:
        data = r.text()[:400]
    for t in data if isinstance(data, list) else []:
        t.pop("credentials", None)
    print(json.dumps({"status": r.status, "targets": data}))
    return 0 if r.status < 300 else 1


def cmd_putrepl(args):
    """Install a one-rule replication configuration on BUCKET."""
    cl = client_for(args)
    on = lambda v: "Enabled" if v else "Disabled"  # noqa: E731
    existing = ("<ExistingObjectReplication><Status>Enabled</Status></ExistingObjectReplication>"
                if args.existing else "")
    xml = (
        "<ReplicationConfiguration><Role>{arn}</Role><Rule><ID>{rid}</ID><Status>Enabled</Status>"
        "<Priority>1</Priority>{existing}"
        "<DeleteMarkerReplication><Status>{dm}</Status></DeleteMarkerReplication>"
        "<DeleteReplication><Status>{dr}</Status></DeleteReplication>"
        "<Filter><Prefix>{prefix}</Prefix></Filter>"
        "<Destination><Bucket>{arn}</Bucket></Destination></Rule></ReplicationConfiguration>"
    ).format(arn=args.arn, rid=args.rule_id, existing=existing, dm=on(not args.no_delete_markers),
             dr=on(not args.no_version_deletes), prefix=args.prefix or "")
    r = cl.request("PUT", "/" + args.bucket, {"replication": ""}, body=xml.encode())
    print(json.dumps({"status": r.status, "body": r.text()[:400]}))
    return 0 if r.status < 300 else 1


def cmd_wipebucket(args):
    """Remove replication config, remote targets, every version, and the bucket."""
    cl = client_for(args)
    cl.request("DELETE", "/" + args.bucket, {"replication": ""})
    r = cl.request("GET", "/rustfs/admin/v3/list-remote-targets", {"bucket": args.bucket})
    try:
        for t in json.loads(r.text()) or []:
            cl.request("DELETE", "/rustfs/admin/v3/remove-remote-target", {"bucket": args.bucket, "arn": t["arn"]})
    except (ValueError, TypeError, KeyError):
        pass
    try:
        items = list_versions(cl, args.bucket)
    except RuntimeError:
        items = []
    for it in items:
        cl.request("DELETE", "/%s/%s" % (args.bucket, it["Key"]), {"versionId": it["VersionId"]})
    r = cl.request("DELETE", "/" + args.bucket)
    print(json.dumps({"deleted_versions": len(items), "bucket_delete_status": r.status}))
    return 0


def cmd_metrics(args):
    cl = client_for(args)
    r = cl.request("GET", "/rustfs/admin/v3/replicationmetrics", {"bucket": args.bucket})
    print(r.text() if r.status == 200 else json.dumps({"status": r.status, "body": r.text()[:300]}))
    return 0 if r.status == 200 else 1


def cmd_compare(args):
    """Compare every version and delete marker in BUCKET (optionally under a
    prefix) between two sites: identity, size, etag, latest flag, content type,
    user metadata, tags, and the replication status each side reports."""
    ep = endpoints()
    ca = ep.get("CA")
    src = Client(args.src_endpoint or ep[args.src.upper() + "_ENDPOINT"], *creds("%s-root" % args.src), ca=ca)
    dst = Client(args.dst_endpoint or ep[args.dst.upper() + "_ENDPOINT"], *creds("%s-root" % args.dst), ca=ca)
    sv = list_versions(src, args.bucket, args.prefix or "")
    dv = list_versions(dst, args.bucket, args.prefix or "")

    def idx(items):
        return {(i["Key"], i.get("VersionId") or "null"): i for i in items}

    si, di = idx(sv), idx(dv)
    missing = sorted(set(si) - set(di))
    extra = sorted(set(di) - set(si))
    diffs = []
    status_counts = {}
    dst_status_counts = {}
    for k in sorted(set(si) & set(di)):
        a, b = si[k], di[k]
        for f in ("type", "IsLatest", "Size", "ETag"):
            if (a.get(f) or "") != (b.get(f) or ""):
                diffs.append({"key": k[0], "version": k[1], "field": f, "src": a.get(f), "dst": b.get(f)})
        if a["type"] == "Version":
            ha = head(src, args.bucket, k[0], k[1])
            hb = head(dst, args.bucket, k[0], k[1])
            st = ha.headers.get("x-amz-replication-status", "(none)")
            status_counts[st] = status_counts.get(st, 0) + 1
            dst_st = hb.headers.get("x-amz-replication-status", "(none)")
            dst_status_counts[dst_st] = dst_status_counts.get(dst_st, 0) + 1
            for h in ("content-type", "x-amz-tagging-count"):
                if ha.headers.get(h) != hb.headers.get(h):
                    diffs.append({"key": k[0], "version": k[1], "field": h, "src": ha.headers.get(h),
                                  "dst": hb.headers.get(h)})
            ma = {x: v for x, v in ha.headers.items() if x.startswith("x-amz-meta-")}
            mb = {x: v for x, v in hb.headers.items() if x.startswith("x-amz-meta-")}
            if ma != mb:
                diffs.append({"key": k[0], "version": k[1], "field": "user-metadata", "src": ma, "dst": mb})
            if args.sha:
                _, sa, _, _ = get_sha(src, args.bucket, k[0], k[1])
                _, sb, _, _ = get_sha(dst, args.bucket, k[0], k[1])
                if sa != sb:
                    diffs.append({"key": k[0], "version": k[1], "field": "sha256", "src": sa, "dst": sb})
            if args.tags:
                ta = cl_tags(src, args.bucket, k[0], k[1])
                tb = cl_tags(dst, args.bucket, k[0], k[1])
                if ta != tb:
                    diffs.append({"key": k[0], "version": k[1], "field": "tags", "src": ta, "dst": tb})
        else:
            dst_status_counts["(delete marker)"] = dst_status_counts.get("(delete marker)", 0) + 1
    out = {"src_versions": len(sv), "dst_versions": len(dv), "missing_on_dst": [list(m) for m in missing],
           "extra_on_dst": [list(m) for m in extra], "field_diffs": diffs,
           "src_replication_status": status_counts, "dst_replication_status": dst_status_counts,
           "identical": not (missing or extra or diffs)}
    print(json.dumps(out))
    return 0 if out["identical"] else 2


def cl_tags(cl, bucket, key, vid):
    r = cl.request("GET", "/%s/%s" % (bucket, key), {"tagging": "", "versionId": vid})
    tags = {}
    if r.status == 200:
        for tag in ET.fromstring(r.body).iter():
            if strip_ns(tag.tag) == "Tag":
                d = {strip_ns(c.tag): c.text for c in tag}
                tags[d["Key"]] = d.get("Value")
    return tags


def cmd_fill(args):
    """Create N objects on a site in parallel (sizes cycle through --sizes), log a manifest."""
    cl0 = client_for(args)
    url, ak, sk, ca = cl0.scheme + "://" + cl0.hosthdr, cl0.ak, cl0.sk, cl0.ca
    sizes = [int(x) for x in args.sizes.split(",")]
    counter = {"n": 0}
    lock = threading.Lock()
    t0 = time.time()

    def worker(idx_list):
        cl = Client(url, ak, sk, ca=ca)
        for i in idx_list:
            size = sizes[i % len(sizes)]
            key = "%s%06d" % (args.prefix, i)
            if size > 64 * 1024 * 1024:
                r, sha = multipart_put(cl, args.bucket, key, size, 16 * 1024 * 1024, key)
            else:
                body = make_body(size, key)
                sha = hashlib.sha256(body).hexdigest()
                r = put_object(cl, args.bucket, key, body)
            if r.status >= 300:
                sys.stderr.write("PUT %s failed %d\n" % (key, r.status))
                continue
            append_manifest(args.manifest, [key, r.headers.get("x-amz-version-id", ""), sha, size,
                                            "%.6f" % r.t_done, "put"])
            with lock:
                counter["n"] += 1

    n = max(1, args.workers)
    with concurrent.futures.ThreadPoolExecutor(max_workers=n) as ex:
        list(ex.map(worker, [list(range(j, args.n, n)) for j in range(n)]))
    print(json.dumps({"written": counter["n"], "seconds": round(time.time() - t0, 2)}))
    return 0


def cmd_watch(args):
    """Poll a bucket's version count on a site until it reaches --expect or --timeout.
    Prints one JSON object with timed samples and the time to completion."""
    cl = client_for(args)
    t0 = time.time()
    samples = []
    done_at = None
    while time.time() - t0 < args.timeout:
        try:
            want = "DeleteMarker" if args.count == "markers" else "Version"
            n = len([v for v in list_versions(cl, args.bucket, args.prefix or "") if v["type"] == want])
        except RuntimeError:
            n = 0
        samples.append([round(time.time() - t0, 1), n])
        if n >= args.expect:
            done_at = time.time() - t0
            break
        time.sleep(args.interval)
    print(json.dumps({"expect": args.expect, "final": samples[-1][1] if samples else 0,
                      "seconds_to_complete": round(done_at, 1) if done_at is not None else None,
                      "t_start_epoch": t0, "samples": samples}))
    return 0 if done_at is not None else 3


def cmd_massdelete(args):
    """DeleteObjects (no version ids) for every current key under a prefix: one delete marker each."""
    import base64
    cl = client_for(args)
    keys = sorted({v["Key"] for v in list_versions(cl, args.bucket, args.prefix) if v["type"] == "Version"
                   and v.get("IsLatest") == "true"})
    t0 = time.time()
    done = 0
    for i in range(0, len(keys), 1000):
        chunk = keys[i:i + 1000]
        xml = "<Delete><Quiet>true</Quiet>%s</Delete>" % "".join(
            "<Object><Key>%s</Key></Object>" % k.replace("&", "&amp;").replace("<", "&lt;") for k in chunk)
        body = xml.encode()
        md5 = base64.b64encode(hashlib.md5(body).digest()).decode()  # noqa: S324 (protocol requirement)
        r = cl.request("POST", "/" + args.bucket, {"delete": ""}, {"content-md5": md5}, body)
        if r.status != 200:
            print(json.dumps({"error": r.status, "body": r.text()[:300]}))
            return 1
        done += len(chunk)
    print(json.dumps({"deleted_keys": done, "seconds": round(time.time() - t0, 3), "t_done": time.time()}))
    return 0


def cmd_undelete(args):
    """Remove the delete marker that is latest on every key under a prefix (restores the previous version)."""
    cl = client_for(args)
    markers = [v for v in list_versions(cl, args.bucket, args.prefix)
               if v["type"] == "DeleteMarker" and v.get("IsLatest") == "true"]
    t0 = time.time()
    bad = 0
    for m in markers:
        r = cl.request("DELETE", "/%s/%s" % (args.bucket, m["Key"]), {"versionId": m["VersionId"]})
        if r.status >= 300:
            bad += 1
    print(json.dumps({"markers_removed": len(markers) - bad, "failed": bad, "seconds": round(time.time() - t0, 3),
                      "t_done": time.time()}))
    return 0 if not bad else 1


def split_clients(args):
    ep = endpoints()
    return {s: Client(ep[s.upper() + "_ENDPOINT"], *creds("%s-root" % s), ca=ep.get("CA")) for s in ("a", "b")}


def cmd_splitwrite(args):
    """Write the same keys on both sites while they cannot talk to each other.

    Groups (i % 4): 0 = A then B after --gap s, 1 = B then A after --gap s,
                    2 = A then B after 50 ms,  3 = B then A after 50 ms.
    Plus two keys that exist before the partition: one deleted on A and
    overwritten on B 0.5 s later, one overwritten on B and deleted on A 0.5 s later.
    """
    cls = split_clients(args)
    rec = []
    for i in range(args.n):
        grp = i % 4
        first = "a" if grp in (0, 2) else "b"
        second = "b" if first == "a" else "a"
        gap = args.gap if grp in (0, 1) else 0.05
        key = "%sg%d/k%03d" % (args.prefix, grp, i)
        r1 = put_object(cls[first], args.bucket, key, ("%s|%s" % (first, key)).encode())
        time.sleep(gap)
        r2 = put_object(cls[second], args.bucket, key, ("%s|%s" % (second, key)).encode())
        rec.append({"key": key, "group": grp, "first": first, "gap": gap, "t_first": r1.t_done, "t_second": r2.t_done,
                    "status": [r1.status, r2.status],
                    "vid": {first: r1.headers.get("x-amz-version-id"), second: r2.headers.get("x-amz-version-id")}})
    k1, k2 = args.prefix + "del-vs-write", args.prefix + "del-after-write"
    d1 = cls["a"].request("DELETE", "/%s/%s" % (args.bucket, k1))
    time.sleep(0.5)
    w1 = put_object(cls["b"], args.bucket, k1, b"b|overwrite-after-delete")
    w2 = put_object(cls["b"], args.bucket, k2, b"b|overwrite-before-delete")
    time.sleep(0.5)
    d2 = cls["a"].request("DELETE", "/%s/%s" % (args.bucket, k2))
    rec.append({"key": k1, "group": "del-vs-write", "first": "a-delete", "t_first": d1.t_done, "t_second": w1.t_done})
    rec.append({"key": k2, "group": "del-after-write", "first": "b-write", "t_first": w2.t_done, "t_second": d2.t_done})
    with open(args.out, "w", encoding="utf-8") as fh:
        json.dump(rec, fh)
    print(json.dumps({"written": len(rec)}))
    return 0


def cmd_splitreport(args):
    cls = split_clients(args)
    rec = json.load(open(args.inp, encoding="utf-8"))
    vers = {s: list_versions(cls[s], args.bucket, args.prefix) for s in ("a", "b")}
    by = {s: {} for s in vers}
    for s, items in vers.items():
        for it in items:
            by[s].setdefault(it["Key"], []).append(it)
    rows = []
    summary = {}
    for r in rec:
        key = r["key"]
        out = {"key": key, "group": r["group"]}
        for s in ("a", "b"):
            lst = by[s].get(key, [])
            latest = [i for i in lst if i.get("IsLatest") == "true"]
            out["n_" + s] = len(lst)
            if latest and latest[0]["type"] == "Version":
                resp = cls[s].request("GET", "/%s/%s" % (args.bucket, key))
                out["latest_" + s] = resp.body.decode("utf-8", "replace")
            elif latest:
                out["latest_" + s] = "(delete marker)"
            else:
                out["latest_" + s] = "(none)"
        out["agree"] = out["latest_a"] == out["latest_b"]
        later = None
        if isinstance(r["group"], int):
            later = r["first"] == "a" and "b" or "a"
            out["later_writer"] = later
            out["winner"] = out["latest_a"].split("|")[0] if "|" in out["latest_a"] else out["latest_a"]
            out["later_writer_won"] = out["winner"] == later
        rows.append(out)
        g = str(r["group"])
        sm = summary.setdefault(g, {"keys": 0, "agree": 0, "later_won": 0, "all_versions_kept": 0})
        sm["keys"] += 1
        sm["agree"] += 1 if out["agree"] else 0
        sm["later_won"] += 1 if out.get("later_writer_won") else 0
        sm["all_versions_kept"] += 1 if (out["n_a"] == out["n_b"] and (out["n_a"] >= 2)) else 0
    print(json.dumps({"summary": summary, "rows": rows}))
    return 0


def cmd_put(args):
    cl = client_for(args)
    meta = dict(m.split("=", 1) for m in (args.meta or []))
    extra = dict(h.split(":", 1) for h in (args.hdr or []))
    if args.multipart:
        seed = args.seed or args.key
        r, sha = multipart_put(cl, args.bucket, args.key, args.size, args.part_size, seed, meta, args.ctype, extra)
        size = args.size
    else:
        body = args.data.encode() if args.data is not None else make_body(args.size, args.seed or args.key)
        sha = hashlib.sha256(body).hexdigest()
        size = len(body)
        r = put_object(cl, args.bucket, args.key, body, meta, args.ctype, args.tags, extra)
    vid = r.headers.get("x-amz-version-id", "")
    out = {"status": r.status, "key": args.key, "version_id": vid, "sha256": sha, "size": size,
           "t_ack": r.t_done, "etag": r.headers.get("etag", "")}
    if r.status >= 300:
        out["error"] = r.text()[:300]
    elif args.manifest:
        append_manifest(args.manifest, [args.key, vid, sha, size, "%.6f" % r.t_done, "put"])
    print(json.dumps(out))
    return 0 if r.status < 300 else 1


def cmd_get(args):
    cl = client_for(args)
    extra = dict(h.split(":", 1) for h in (args.hdr or []))
    st, sha, size, h = get_sha(cl, args.bucket, args.key, args.version_id, extra)
    print(json.dumps({"status": st, "sse": h.get("x-amz-server-side-encryption"),
                      "kms_key": h.get("x-amz-server-side-encryption-aws-kms-key-id"),
                      "ssec": h.get("x-amz-server-side-encryption-customer-algorithm"),
                      "lock_mode": h.get("x-amz-object-lock-mode"), "retain_until": h.get("x-amz-object-lock-retain-until-date"),
                      "legal_hold": h.get("x-amz-object-lock-legal-hold"), "sha256": sha, "size": size,
                      "version_id": h.get("x-amz-version-id"), "content_type": h.get("content-type"),
                      "delete_marker": h.get("x-amz-delete-marker"),
                      "meta": {k: v for k, v in h.items() if k.startswith("x-amz-meta-")},
                      "tagcount": h.get("x-amz-tagging-count"),
                      "replication_status": h.get("x-amz-replication-status")}))
    return 0 if st < 300 else 1


def cmd_head(args):
    cl = client_for(args)
    extra = dict(h.split(":", 1) for h in (args.hdr or []))
    r = head(cl, args.bucket, args.key, args.version_id, extra)
    print(json.dumps({"status": r.status, "headers": {k: v for k, v in r.headers.items()
                                                     if k.startswith(("x-amz", "content-", "etag", "last-mod"))}}))
    return 0 if r.status < 300 else 1


def cmd_delete(args):
    cl = client_for(args)
    q = {"versionId": args.version_id} if args.version_id else {}
    r = cl.request("DELETE", "/%s/%s" % (args.bucket, args.key), q)
    out = {"status": r.status, "version_id": r.headers.get("x-amz-version-id"),
           "delete_marker": r.headers.get("x-amz-delete-marker"), "t_ack": r.t_done}
    if r.status >= 300:
        out["error"] = r.text()[:300]
    elif args.manifest:
        append_manifest(args.manifest, [args.key, out["version_id"] or "", "", 0, "%.6f" % r.t_done,
                                        "delete-version" if args.version_id else "delete-marker"])
    print(json.dumps(out))
    return 0 if r.status < 300 else 1


def cmd_versions(args):
    cl = client_for(args)
    items = list_versions(cl, args.bucket, args.prefix or "")
    if args.json:
        print(json.dumps(items))
    else:
        for it in items:
            print("\t".join([it["type"], it["Key"], it.get("VersionId") or "", it.get("IsLatest") or "",
                             it.get("Size") or "", it.get("ETag") or ""]))
    return 0


def cmd_tagset(args):
    cl = client_for(args)
    xml = "<Tagging><TagSet>%s</TagSet></Tagging>" % "".join(
        "<Tag><Key>%s</Key><Value>%s</Value></Tag>" % tuple(t.split("=", 1)) for t in args.tags)
    q = {"tagging": ""}
    if args.version_id:
        q["versionId"] = args.version_id
    r = cl.request("PUT", "/%s/%s" % (args.bucket, args.key), q, body=xml.encode())
    print(json.dumps({"status": r.status, "t_ack": r.t_done}))
    return 0 if r.status < 300 else 1


def cmd_gettags(args):
    cl = client_for(args)
    q = {"tagging": ""}
    if args.version_id:
        q["versionId"] = args.version_id
    r = cl.request("GET", "/%s/%s" % (args.bucket, args.key), q)
    tags = {}
    if r.status == 200:
        root = ET.fromstring(r.body)
        for tag in root.iter():
            if strip_ns(tag.tag) == "Tag":
                d = {strip_ns(c.tag): c.text for c in tag}
                tags[d["Key"]] = d.get("Value")
    print(json.dumps({"status": r.status, "tags": tags}))
    return 0 if r.status < 300 else 1


def cmd_verify(args):
    """Check every manifest row against an endpoint: version present, sha256 equal."""
    allrows = read_manifest(args.manifest)
    purged = {(r["key"], r["version_id"]) for r in allrows if r["op"] == "delete-version"}
    rows = [r for r in allrows if r["op"] == "put" and (r["key"], r["version_id"]) not in purged]
    ep = endpoints()
    ak, sk = creds(args.cred_name or "%s-root" % args.site)
    url = args.endpoint or ep[args.site.upper() + "_ENDPOINT"]
    missing, mismatch, ok = [], [], 0
    lock = threading.Lock()

    def work(chunk):
        nonlocal ok
        cl = Client(url, ak, sk, ca=ep.get("CA"))
        for row in chunk:
            try:
                vid = None if args.current else (row["version_id"] or None)
                if args.head_only:
                    r = head(cl, args.bucket, row["key"], vid)
                    sha = row["sha256"]
                    st = r.status
                    size = int(r.headers.get("content-length", -1)) if st == 200 else -1
                    if st == 200 and size != int(row["size"]):
                        sha = "size-mismatch"
                else:
                    st, sha, size, _ = get_sha(cl, args.bucket, row["key"], vid)
            except Exception as exc:  # noqa: BLE001
                st, sha = -1, str(exc)
            with lock:
                if st == 404:
                    missing.append(row)
                elif st != 200:
                    mismatch.append(dict(row, got_status=st))
                elif sha != row["sha256"]:
                    mismatch.append(dict(row, got_sha=sha))
                else:
                    ok += 1

    n = max(1, args.workers)
    chunks = [rows[i::n] for i in range(n)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=n) as ex:
        list(ex.map(work, chunks))
    out = {"checked": len(rows), "ok": ok, "missing": len(missing), "mismatch": len(mismatch),
           "skipped_purged": len(purged)}
    if args.report:
        with open(args.report, "w", encoding="utf-8") as fh:
            json.dump({"summary": out, "missing": missing, "mismatch": mismatch}, fh, indent=1)
    print(json.dumps(out))
    return 0 if not missing and not mismatch else 2


def cmd_lag(args):
    """Write N objects to A, record time from PUT ack until readable on B.

    paced: one writer, `interval` seconds between PUTs, B polled by HEAD of the
           exact key and version every `poll` seconds.
    burst: `workers` writers PUT as fast as they can; B is swept with ListObjectsV2
           on the prefix to find first appearance (resolution = sweep time).
    """
    ep = endpoints()
    src = Client(args.src_endpoint or ep[args.src.upper() + "_ENDPOINT"], *creds("%s-root" % args.src), ca=ep.get("CA"))
    dst_url = args.dst_endpoint or ep[args.dst.upper() + "_ENDPOINT"]
    dak, dsk = creds("%s-root" % args.dst)
    prefix = args.prefix
    acks = {}  # key -> (t_ack, version_id, size)
    seen = {}  # key -> t_seen
    status_seen = {}  # key -> t when A first reported COMPLETED
    sweeps = []
    ack_lock = threading.Lock()
    stop = threading.Event()
    writer_done = threading.Event()
    size = args.size
    result = {"mode": args.mode, "n": args.n, "size": size}

    def writer(idx_list):
        cl = Client(args.src_endpoint or ep[args.src.upper() + "_ENDPOINT"], *creds("%s-root" % args.src), ca=ep.get("CA"))
        for i in idx_list:
            key = "%s%06d" % (prefix, i)
            if size > args.multipart_over:
                r, sha = multipart_put(cl, args.bucket, key, size, args.part_size, key)
            else:
                body = make_body(size, key)
                sha = hashlib.sha256(body).hexdigest()
                r = put_object(cl, args.bucket, key, body)
            if r.status >= 300:
                sys.stderr.write("PUT %s failed %d %s\n" % (key, r.status, r.text()[:200]))
                continue
            vid = r.headers.get("x-amz-version-id", "")
            with ack_lock:
                acks[key] = (r.t_done, vid, size, sha)
            if args.manifest:
                append_manifest(args.manifest, [key, vid, sha, size, "%.6f" % r.t_done, "put"])
            if args.interval:
                time.sleep(args.interval)

    def paced_poller(key):
        cl = Client(dst_url, dak, dsk, ca=ep.get("CA"))
        while key not in acks:
            if writer_done.is_set():
                return
            time.sleep(0.002)
        t_ack, vid, sz, _ = acks[key]
        deadline = t_ack + args.timeout
        while time.time() < deadline:
            r = head(cl, args.bucket, key, vid or None)
            if r.status == 200 and int(r.headers.get("content-length", -1)) == sz:
                seen[key] = r.t_done
                break
            time.sleep(args.poll)
        if args.status_poll:
            scl = Client(args.src_endpoint or ep[args.src.upper() + "_ENDPOINT"], *creds("%s-root" % args.src),
                         ca=ep.get("CA"))
            while time.time() < deadline:
                r = head(scl, args.bucket, key, vid or None)
                if r.headers.get("x-amz-replication-status") == "COMPLETED":
                    status_seen[key] = r.t_done
                    return
                time.sleep(args.poll)

    def sweeper():
        cl = Client(dst_url, dak, dsk, ca=ep.get("CA"))
        while not stop.is_set():
            t0 = time.time()
            try:
                keys = list_keys(cl, args.bucket, prefix)
            except Exception as exc:  # noqa: BLE001
                sys.stderr.write("sweep error: %s\n" % exc)
                time.sleep(0.5)
                continue
            t1 = time.time()
            sweeps.append(t1 - t0)
            for k in keys:
                if k not in seen:
                    seen[k] = t1
            time.sleep(args.poll)

    t_start = time.time()
    if args.mode == "paced":
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.n + 1) as ex:
            futs = [ex.submit(paced_poller, "%s%06d" % (prefix, i)) for i in range(args.n)]
            w = ex.submit(writer, list(range(args.n)))
            try:
                w.result()
            finally:
                writer_done.set()
            for f in futs:
                f.result()
    else:
        sw = threading.Thread(target=sweeper, daemon=True)
        sw.start()
        n = max(1, args.workers)
        chunks = [list(range(j, args.n, n)) for j in range(n)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=n) as ex:
            list(ex.map(writer, chunks))
        t_writes_done = time.time()
        result["write_phase_s"] = round(t_writes_done - t_start, 3)
        result["write_rate_per_s"] = round(len(acks) / max(t_writes_done - t_start, 1e-9), 1)
        deadline = t_writes_done + args.timeout
        while time.time() < deadline and len(seen) < len(acks):
            time.sleep(0.2)
        stop.set()
        sw.join(timeout=5)
        if sweeps:
            result["sweep_s"] = summarize(sweeps)
    lags = []
    never = []
    for k, (t_ack, vid, sz, sha) in acks.items():
        if k in seen:
            lags.append(max(0.0, seen[k] - t_ack))
        else:
            never.append(k)
    t_last_ack = max((a[0] for a in acks.values()), default=None)
    t_last_seen = max(seen.values(), default=None)
    result.update({"acked": len(acks), "replicated_seen": len(lags), "not_seen": len(never),
                   "lag_seconds": summarize(lags), "total_s": round(time.time() - t_start, 3),
                   "t_last_ack": t_last_ack, "t_last_seen": t_last_seen})
    if status_seen:
        result["status_completed_lag_seconds"] = summarize(
            [max(0.0, status_seen[k] - acks[k][0]) for k in status_seen if k in acks])
    if args.mode == "burst" and acks:
        # sample the status header on A for a spread of keys
        scl = Client(args.src_endpoint or ep[args.src.upper() + "_ENDPOINT"], *creds("%s-root" % args.src),
                     ca=ep.get("CA"))
        sample = sorted(acks)[:: max(1, len(acks) // 100)]
        counts = {}
        for k in sample:
            r = head(scl, args.bucket, k, acks[k][1] or None)
            st = r.headers.get("x-amz-replication-status", "(none)")
            counts[st] = counts.get(st, 0) + 1
        result["status_sample_on_src"] = counts
    if lags and t_last_ack is not None and t_last_seen is not None:
        result["drain_after_last_ack_s"] = round(max(0.0, t_last_seen - t_last_ack), 3)
    if args.lag_csv:
        with open(args.lag_csv, "w", newline="", encoding="utf-8") as fh:
            w = csv.writer(fh)
            w.writerow(["key", "t_ack_epoch", "t_seen_epoch", "lag_s"])
            for k, (t_ack, _, _, _) in sorted(acks.items()):
                w.writerow([k, "%.6f" % t_ack, "%.6f" % seen[k] if k in seen else "",
                            "%.6f" % (seen[k] - t_ack) if k in seen else ""])
    print(json.dumps(result))
    return 0 if not never else 3


def cmd_writeloop(args):
    """Sequential PUTs with a durable ack log; stops after `max_fail` consecutive errors."""
    ep = endpoints()
    cl = Client(args.endpoint or ep[args.site.upper() + "_ENDPOINT"], *creds(args.cred_name or "%s-root" % args.site),
                ca=ep.get("CA"))
    cl.timeout = args.timeout
    n = 0
    fails = 0
    t_end = time.time() + args.duration
    first_fail = None
    while time.time() < t_end and fails < args.max_fail:
        key = "%s%06d" % (args.prefix, n)
        body = make_body(args.size, key)
        sha = hashlib.sha256(body).hexdigest()
        r = None
        try:
            r = put_object(cl, args.bucket, key, body)
            ok = r.status < 300
            if not ok:
                sys.stderr.write("PUT %s -> %d\n" % (key, r.status))
        except Exception as exc:  # noqa: BLE001
            ok = False
            cl.close()
            sys.stderr.write("PUT %s error %s\n" % (key, exc))
        if ok and r is not None:
            fails = 0
            append_manifest(args.manifest, [key, r.headers.get("x-amz-version-id", ""), sha, args.size,
                                            "%.6f" % r.t_done, "put"])
        else:
            fails += 1
            first_fail = first_fail or time.time()
            time.sleep(0.2)
        n += 1
        if args.interval:
            time.sleep(args.interval)
    print(json.dumps({"attempted": n, "stopped_after_failures": fails >= args.max_fail,
                      "first_fail_epoch": first_fail, "t_end": time.time()}))
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    def common(sp, bucket=True, key=False):
        sp.add_argument("--site", default="a")
        sp.add_argument("--cred", default="root", help="root | app | repl, or a full creds file name")
        sp.add_argument("--endpoint", help="override the site endpoint")
        if bucket:
            sp.add_argument("--bucket", required=True)
        if key:
            sp.add_argument("--key", required=True)
        return sp

    s = common(sub.add_parser("raw"), bucket=False)
    s.add_argument("method")
    s.add_argument("path", help="/bucket/key?query or /rustfs/admin/v3/...?query")
    s.add_argument("--json")
    s.add_argument("--body-file")
    s.add_argument("--out", help="write the response body to this file (mode 600)")
    s.add_argument("--header", action="append")
    s.add_argument("--headers", action="store_true")
    s.add_argument("--status-only", action="store_true")
    s.set_defaults(fn=cmd_raw)

    s = common(sub.add_parser("adduser"), bucket=False)
    s.add_argument("--user-creds", required=True, help="creds file name of the user to create")
    s.set_defaults(fn=cmd_adduser)

    s = common(sub.add_parser("addpolicy"), bucket=False)
    s.add_argument("--name", required=True)
    s.add_argument("--policy-file", required=True)
    s.add_argument("--bucket-name")
    s.set_defaults(fn=cmd_addpolicy)

    s = common(sub.add_parser("attach"), bucket=False)
    s.add_argument("--name", required=True)
    s.add_argument("--user-creds", required=True)
    s.set_defaults(fn=cmd_attach)

    s = common(sub.add_parser("settarget"))
    s.add_argument("--target-endpoint", required=True)
    s.add_argument("--target-creds", required=True)
    s.add_argument("--target-bucket")
    s.add_argument("--health-seconds", type=int, default=5)
    s.set_defaults(fn=cmd_settarget)

    s = common(sub.add_parser("listtargets"))
    s.set_defaults(fn=cmd_listtargets)

    s = common(sub.add_parser("putrepl"))
    s.add_argument("--arn", required=True)
    s.add_argument("--rule-id", default="rule-1")
    s.add_argument("--prefix")
    s.add_argument("--existing", action="store_true", help="ExistingObjectReplication Enabled")
    s.add_argument("--no-delete-markers", action="store_true")
    s.add_argument("--no-version-deletes", action="store_true")
    s.set_defaults(fn=cmd_putrepl)

    s = common(sub.add_parser("wipebucket"))
    s.set_defaults(fn=cmd_wipebucket)

    s = common(sub.add_parser("metrics"))
    s.set_defaults(fn=cmd_metrics)

    s = sub.add_parser("compare")
    s.add_argument("--site", help=argparse.SUPPRESS)  # accepted and ignored (see --src/--dst)
    s.add_argument("--src", default="a")
    s.add_argument("--dst", default="b")
    s.add_argument("--src-endpoint")
    s.add_argument("--dst-endpoint")
    s.add_argument("--bucket", required=True)
    s.add_argument("--prefix")
    s.add_argument("--sha", action="store_true", help="also compare sha256 of every version")
    s.add_argument("--tags", action="store_true", help="also compare object tags")
    s.set_defaults(fn=cmd_compare)

    s = common(sub.add_parser("fill"))
    s.add_argument("--prefix", required=True)
    s.add_argument("--n", type=int, required=True)
    s.add_argument("--sizes", default="1024")
    s.add_argument("--workers", type=int, default=8)
    s.add_argument("--manifest", required=True)
    s.set_defaults(fn=cmd_fill)

    s = common(sub.add_parser("watch"))
    s.add_argument("--prefix")
    s.add_argument("--expect", type=int, required=True)
    s.add_argument("--count", choices=["versions", "markers"], default="versions")
    s.add_argument("--timeout", type=float, default=600)
    s.add_argument("--interval", type=float, default=5)
    s.set_defaults(fn=cmd_watch)

    s = common(sub.add_parser("massdelete"))
    s.add_argument("--prefix", required=True)
    s.set_defaults(fn=cmd_massdelete)

    s = common(sub.add_parser("undelete"))
    s.add_argument("--prefix", required=True)
    s.set_defaults(fn=cmd_undelete)

    s = sub.add_parser("splitwrite")
    s.add_argument("--site", help=argparse.SUPPRESS)
    s.add_argument("--bucket", required=True)
    s.add_argument("--prefix", required=True)
    s.add_argument("--n", type=int, default=40)
    s.add_argument("--gap", type=float, default=2.0)
    s.add_argument("--out", required=True)
    s.set_defaults(fn=cmd_splitwrite)

    s = sub.add_parser("splitreport")
    s.add_argument("--site", help=argparse.SUPPRESS)
    s.add_argument("--bucket", required=True)
    s.add_argument("--prefix", required=True)
    s.add_argument("--in", dest="inp", required=True)
    s.set_defaults(fn=cmd_splitreport)

    s = common(sub.add_parser("put"), key=True)
    s.add_argument("--hdr", action="append", help="extra request header NAME:VALUE")
    s.add_argument("--size", type=int, default=1024)
    s.add_argument("--data")
    s.add_argument("--seed")
    s.add_argument("--meta", action="append")
    s.add_argument("--ctype")
    s.add_argument("--tags")
    s.add_argument("--multipart", action="store_true")
    s.add_argument("--part-size", type=int, default=16 * 1024 * 1024)
    s.add_argument("--manifest")
    s.set_defaults(fn=cmd_put)

    s = common(sub.add_parser("get"), key=True)
    s.add_argument("--hdr", action="append", help="extra request header NAME:VALUE")
    s.add_argument("--version-id")
    s.set_defaults(fn=cmd_get)

    s = common(sub.add_parser("head"), key=True)
    s.add_argument("--hdr", action="append", help="extra request header NAME:VALUE")
    s.add_argument("--version-id")
    s.set_defaults(fn=cmd_head)

    s = common(sub.add_parser("delete"), key=True)
    s.add_argument("--version-id")
    s.add_argument("--manifest")
    s.set_defaults(fn=cmd_delete)

    s = common(sub.add_parser("versions"))
    s.add_argument("--prefix")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_versions)

    s = common(sub.add_parser("tagset"), key=True)
    s.add_argument("--version-id")
    s.add_argument("tags", nargs="+")
    s.set_defaults(fn=cmd_tagset)

    s = common(sub.add_parser("gettags"), key=True)
    s.add_argument("--version-id")
    s.set_defaults(fn=cmd_gettags)

    s = common(sub.add_parser("verify"))
    s.add_argument("--manifest", required=True)
    s.add_argument("--cred-name")
    s.add_argument("--workers", type=int, default=8)
    s.add_argument("--head-only", action="store_true")
    s.add_argument("--current", action="store_true", help="read the current version, ignore version ids")
    s.add_argument("--report")
    s.set_defaults(fn=cmd_verify)

    s = sub.add_parser("lag")
    s.add_argument("--site", help=argparse.SUPPRESS)
    s.add_argument("--src", default="a")
    s.add_argument("--dst", default="b")
    s.add_argument("--src-endpoint")
    s.add_argument("--dst-endpoint")
    s.add_argument("--bucket", required=True)
    s.add_argument("--prefix", required=True)
    s.add_argument("--mode", choices=["paced", "burst"], default="paced")
    s.add_argument("--n", type=int, default=50)
    s.add_argument("--size", type=int, default=1024)
    s.add_argument("--interval", type=float, default=0.0, help="seconds between PUTs (paced)")
    s.add_argument("--poll", type=float, default=0.02)
    s.add_argument("--workers", type=int, default=16)
    s.add_argument("--timeout", type=float, default=300.0)
    s.add_argument("--multipart-over", type=int, default=64 * 1024 * 1024)
    s.add_argument("--part-size", type=int, default=16 * 1024 * 1024)
    s.add_argument("--manifest")
    s.add_argument("--lag-csv")
    s.add_argument("--status-poll", action="store_true", help="paced: also time x-amz-replication-status=COMPLETED on src")
    s.set_defaults(fn=cmd_lag)

    s = common(sub.add_parser("writeloop"))
    s.add_argument("--prefix", required=True)
    s.add_argument("--manifest", required=True)
    s.add_argument("--size", type=int, default=1024)
    s.add_argument("--duration", type=float, default=60.0)
    s.add_argument("--interval", type=float, default=0.0)
    s.add_argument("--timeout", type=float, default=10.0)
    s.add_argument("--max-fail", type=int, default=3)
    s.add_argument("--cred-name")
    s.set_defaults(fn=cmd_writeloop)

    args = p.parse_args()
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
