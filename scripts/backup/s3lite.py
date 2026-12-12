#!/usr/bin/env python3
"""Small standard-library S3 client used as the independent checker in the backup drill.

It signs requests with SigV4 itself and shares no code with rclone, so a bug in one
cannot hide a bug in the other. It seeds data, mutates it, verifies buckets against a
manifest, and can send arbitrary signed requests for protocol experiments.

Environment: S3_ENDPOINT (http://host:port), S3_ACCESS_KEY, S3_SECRET_KEY, S3_REGION.
Python 3.9 or newer, no third-party packages.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import hmac
import http.client
import json
import math
import os
import random
import sys
import threading
import time
import urllib.parse
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor, as_completed
from typing import Any, Iterable

SAFE = "-_.~"


def _env(name: str) -> str:
    val = os.environ.get(name, "")
    if val == "":
        sys.exit(f"missing environment variable {name}")
    return val


class S3:
    """One instance per thread: it owns a keep-alive connection."""

    def __init__(self) -> None:
        ep = urllib.parse.urlparse(_env("S3_ENDPOINT"))
        self.scheme = ep.scheme
        self.netloc = ep.netloc
        self.ak = _env("S3_ACCESS_KEY")
        self.sk = _env("S3_SECRET_KEY")
        self.region = os.environ.get("S3_REGION") or "us-east-1"
        self.conn: http.client.HTTPConnection | None = None
        self.retries = 0

    def _connect(self) -> http.client.HTTPConnection:
        if self.conn is None:
            cls = http.client.HTTPSConnection if self.scheme == "https" else http.client.HTTPConnection
            self.conn = cls(self.netloc, timeout=300)
        return self.conn

    def _sign(self, method: str, path: str, query: list[tuple[str, str]], headers: dict[str, str],
              payload_hash: str) -> tuple[str, str]:
        now = dt.datetime.now(dt.timezone.utc)
        amz = now.strftime("%Y%m%dT%H%M%SZ")
        day = now.strftime("%Y%m%d")
        headers["host"] = self.netloc
        headers["x-amz-date"] = amz
        headers["x-amz-content-sha256"] = payload_hash
        cq = "&".join(f"{urllib.parse.quote(k, safe=SAFE)}={urllib.parse.quote(v, safe=SAFE)}"
                      for k, v in sorted(query))
        cu = urllib.parse.quote(path, safe="/" + SAFE)
        names = sorted(h.lower() for h in headers)
        canon_headers = "".join(f"{n}:{' '.join(str(headers[n]).split())}\n" for n in names)
        signed = ";".join(names)
        creq = "\n".join([method, cu, cq, canon_headers, signed, payload_hash])
        scope = f"{day}/{self.region}/s3/aws4_request"
        sts = "\n".join(["AWS4-HMAC-SHA256", amz, scope, hashlib.sha256(creq.encode()).hexdigest()])

        def h(key: bytes, msg: str) -> bytes:
            return hmac.new(key, msg.encode(), hashlib.sha256).digest()

        k = h(h(h(h(("AWS4" + self.sk).encode(), day), self.region), "s3"), "aws4_request")
        sig = hmac.new(k, sts.encode(), hashlib.sha256).hexdigest()
        headers["authorization"] = (f"AWS4-HMAC-SHA256 Credential={self.ak}/{scope}, "
                                    f"SignedHeaders={signed}, Signature={sig}")
        return cu, cq

    def request(self, method: str, path: str, query: Iterable[tuple[str, str]] = (),
                headers: dict[str, str] | None = None, body: bytes = b"",
                payload_hash: str | None = None, retry: bool = True) -> tuple[int, dict[str, str], bytes]:
        q = list(query)
        attempts = 4 if retry else 1
        last: Exception | None = None
        for attempt in range(attempts):
            hdrs = {k.lower(): v for k, v in (headers or {}).items()}
            ph = payload_hash or hashlib.sha256(body).hexdigest()
            cu, cq = self._sign(method, path, q, hdrs, ph)
            try:
                conn = self._connect()
                conn.request(method, cu + ("?" + cq if cq else ""), body=body if body else None, headers=hdrs)
                resp = conn.getresponse()
                data = resp.read()
                rh = {k.lower(): v for k, v in resp.getheaders()}
                if resp.status >= 500 and retry and attempt < attempts - 1:
                    self.retries += 1
                    time.sleep(0.5 * (attempt + 1))
                    continue
                return resp.status, rh, data
            except (OSError, http.client.HTTPException) as exc:
                last = exc
                self.conn = None
                self.retries += 1
                time.sleep(0.5 * (attempt + 1))
        raise RuntimeError(f"{method} {path} failed after {attempts} attempts: {last}")

    # --- object helpers -------------------------------------------------
    def put(self, bucket: str, key: str, data: bytes, content_type: str, meta: dict[str, str],
            extra: dict[str, str] | None = None) -> tuple[int, dict[str, str], bytes]:
        h = {"content-type": content_type}
        h.update({f"x-amz-meta-{k}": v for k, v in meta.items()})
        h.update(extra or {})
        return self.request("PUT", f"/{bucket}/{key}", headers=h, body=data)

    def multipart_put(self, bucket: str, key: str, data: bytes, part_size: int, content_type: str,
                      meta: dict[str, str]) -> str:
        h = {"content-type": content_type}
        h.update({f"x-amz-meta-{k}": v for k, v in meta.items()})
        st, _, body = self.request("POST", f"/{bucket}/{key}", [("uploads", "")], h)
        if st != 200:
            raise RuntimeError(f"initiate multipart: {st} {body[:200]!r}")
        upload_id = _xml_find(body, "UploadId")
        parts = []
        for n, off in enumerate(range(0, len(data), part_size), start=1):
            chunk = data[off:off + part_size]
            st, rh, body = self.request("PUT", f"/{bucket}/{key}", [("partNumber", str(n)), ("uploadId", upload_id)],
                                        body=chunk)
            if st != 200:
                raise RuntimeError(f"upload part {n}: {st} {body[:200]!r}")
            parts.append((n, rh["etag"]))
        xml = "<CompleteMultipartUpload>" + "".join(
            f"<Part><PartNumber>{n}</PartNumber><ETag>{e}</ETag></Part>" for n, e in parts) + "</CompleteMultipartUpload>"
        st, _, body = self.request("POST", f"/{bucket}/{key}", [("uploadId", upload_id)], body=xml.encode())
        if st != 200 or b"<Error>" in body:
            raise RuntimeError(f"complete multipart: {st} {body[:300]!r}")
        return _xml_find(body, "ETag")

    def list_objects(self, bucket: str, prefix: str = "") -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        token = ""
        while True:
            q = [("list-type", "2"), ("encoding-type", "url"), ("max-keys", "1000")]
            if prefix:
                q.append(("prefix", prefix))
            if token:
                q.append(("continuation-token", token))
            st, _, body = self.request("GET", f"/{bucket}", q)
            if st != 200:
                raise RuntimeError(f"list {bucket}: {st} {body[:300]!r}")
            root = ET.fromstring(body)
            for c in _children(root, "Contents"):
                out.append({"key": urllib.parse.unquote_plus(_text(c, "Key")), "size": int(_text(c, "Size")),
                            "etag": _text(c, "ETag").strip('"'), "mtime": _text(c, "LastModified")})
            if _text(root, "IsTruncated") == "true":
                token = _text(root, "NextContinuationToken")
            else:
                return out

    def list_versions(self, bucket: str, prefix: str = "") -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        km, vm = "", ""
        while True:
            q = [("versions", ""), ("encoding-type", "url"), ("max-keys", "1000")]
            if prefix:
                q.append(("prefix", prefix))
            if km:
                q.append(("key-marker", km))
            if vm:
                q.append(("version-id-marker", vm))
            st, _, body = self.request("GET", f"/{bucket}", q)
            if st != 200:
                raise RuntimeError(f"list versions {bucket}: {st} {body[:300]!r}")
            root = ET.fromstring(body)
            for c in list(_children(root, "Version")) + list(_children(root, "DeleteMarker")):
                out.append({"key": urllib.parse.unquote_plus(_text(c, "Key")), "version_id": _text(c, "VersionId"),
                            "latest": _text(c, "IsLatest") == "true", "marker": c.tag.endswith("DeleteMarker"),
                            "size": int(_text(c, "Size") or 0), "etag": _text(c, "ETag").strip('"'),
                            "mtime": _text(c, "LastModified")})
            if _text(root, "IsTruncated") == "true":
                km = urllib.parse.unquote_plus(_text(root, "NextKeyMarker"))
                vm = _text(root, "NextVersionIdMarker")
            else:
                return out


def _strip(tag: str) -> str:
    return tag.split("}", 1)[-1]


def _children(el: ET.Element, name: str) -> list[ET.Element]:
    return [c for c in el if _strip(c.tag) == name]


def _text(el: ET.Element, name: str) -> str:
    for c in el:
        if _strip(c.tag) == name:
            return c.text or ""
    return ""


def _xml_find(body: bytes, name: str) -> str:
    for el in ET.fromstring(body).iter():
        if _strip(el.tag) == name:
            return el.text or ""
    raise RuntimeError(f"{name} not found in {body[:200]!r}")


# --- deterministic content ----------------------------------------------------------
def content(bucket: str, key: str, gen: int, size: int) -> bytes:
    return random.Random(f"{bucket}/{key}/{gen}").randbytes(size) if size else b""


def pick_size(rng: random.Random) -> int:
    return max(20_000, min(2_000_000, int(rng.lognormvariate(math.log(150_000), 1.0))))


def make_key(tenant: str, i: int, rng: random.Random) -> tuple[str, str]:
    kind = i % 10
    if kind <= 5:
        return f"{tenant}/docs/2026/{(i % 12) + 1:02d}/doc-{i:06d}.pdf", "application/pdf"
    if kind == 6:
        return f"{tenant}/images/photo {i:06d}.jpg", "image/jpeg"
    if kind == 7:
        return f"{tenant}/Relatórios/relatório-ação-{i:06d}.txt", "text/plain; charset=utf-8"
    if kind == 8:
        return f"{tenant}/日本語/ファイル {i:06d}.json", "application/json"
    return f"{tenant}/misc/a+b&c=d %20 {i:06d}.bin", "application/octet-stream"


def make_meta(tenant: str, i: int, gen: int) -> dict[str, str]:
    return {"tenant-id": tenant, "doc-id": str(i), "uploader": f"user-{i % 97}", "gen": str(gen)}


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


# --- commands -------------------------------------------------------------------------
def cmd_seed(a: argparse.Namespace) -> None:
    tenants = a.buckets.split(",")
    os.makedirs(a.manifest_dir, exist_ok=True)
    rng = random.Random(a.seed)
    jobs: list[dict[str, Any]] = []
    for idx in range(a.objects):
        t = tenants[idx % len(tenants)]
        key, ct = make_key(t, idx, rng)
        size = 0 if idx % 1000 == 7 else pick_size(rng)
        jobs.append({"bucket": t, "key": key, "size": size, "content_type": ct, "meta": make_meta(t, idx, 0),
                     "multipart": 0})
    # a few large objects: three multipart (different part sizes), one single-part
    big = [(tenants[0], f"{tenants[0]}/archive/big-1.bin", 100, 16), (tenants[0], f"{tenants[0]}/archive/big-2.bin", 120, 8),
           (tenants[1 % len(tenants)], f"{tenants[1 % len(tenants)]}/archive/big-3.bin", 100, 0),
           (tenants[2 % len(tenants)], f"{tenants[2 % len(tenants)]}/archive/big-4.bin", 110, 32)]
    for b, k, mb, part in big:
        # --big-mb scales the large objects (default 100 keeps 100/120/100/110 MiB). A multipart object
        # needs at least two parts of 5 MiB or more, so the part size is adjusted to the scaled size.
        mb = max(11, mb * a.big_mb // 100)
        if part:
            part = max(5, min(part, mb // 2))
        jobs.append({"bucket": b, "key": k, "size": mb * 1024 * 1024, "content_type": "application/octet-stream",
                     "meta": {"tenant-id": b, "kind": "big"}, "multipart": part * 1024 * 1024})
    lock = threading.Lock()
    results: list[dict[str, Any]] = []
    errors: list[str] = []
    tls = threading.local()

    def work(job: dict[str, Any]) -> None:
        cli: S3 = getattr(tls, "c", None) or S3()
        tls.c = cli
        data = content(job["bucket"], job["key"], 0, job["size"])
        if job["multipart"]:
            etag = cli.multipart_put(job["bucket"], job["key"], data, job["multipart"], job["content_type"], job["meta"])
        else:
            st, rh, body = cli.put(job["bucket"], job["key"], data, job["content_type"], job["meta"])
            if st != 200:
                with lock:
                    errors.append(f"{job['bucket']}/{job['key']}: {st} {body[:200]!r}")
                return
            etag = rh.get("etag", "")
        rec = {"bucket": job["bucket"], "key": job["key"], "size": job["size"], "sha256": sha(data),
               "content_type": job["content_type"], "meta": job["meta"], "etag": etag.strip('"'),
               "multipart": bool(job["multipart"])}
        with lock:
            results.append(rec)

    t0 = time.time()
    with ThreadPoolExecutor(max_workers=a.threads) as ex:
        list(ex.map(work, jobs))
    dur = time.time() - t0
    _write_manifests(a.manifest_dir, results)
    total = sum(r["size"] for r in results)
    print(json.dumps({"objects": len(results), "errors": len(errors), "bytes": total, "seconds": round(dur, 2),
                      "mb_per_s": round(total / dur / 1e6, 1), "obj_per_s": round(len(results) / dur, 1)}))
    for e in errors[:10]:
        print("ERR", e, file=sys.stderr)
    sys.exit(1 if errors else 0)


def _write_manifests(d: str, recs: list[dict[str, Any]]) -> None:
    by: dict[str, list[dict[str, Any]]] = {}
    for r in recs:
        by.setdefault(r["bucket"], []).append(r)
    for b, rs in by.items():
        rs.sort(key=lambda r: r["key"])
        with open(os.path.join(d, f"{b}.jsonl"), "w", encoding="utf-8") as f:
            for r in rs:
                f.write(json.dumps(r, ensure_ascii=False, sort_keys=True) + "\n")


def _load_manifests(d: str) -> list[dict[str, Any]]:
    recs = []
    for fn in sorted(os.listdir(d)):
        if fn.endswith(".jsonl"):
            with open(os.path.join(d, fn), encoding="utf-8") as f:
                recs += [json.loads(line) for line in f if line.strip()]
    return recs


def cmd_verify(a: argparse.Namespace) -> None:
    """Independent verification: list each bucket, download every object, hash it, compare."""
    recs = _load_manifests(a.manifest_dir)
    if a.bucket:
        wanted = set(a.bucket.split(","))
        recs = [r for r in recs if r["bucket"] in wanted]
    if a.prefix:
        recs = [r for r in recs if r["key"].startswith(a.prefix)]
    buckets = sorted({r["bucket"] for r in recs})
    problems: list[str] = []
    tls = threading.local()
    lock = threading.Lock()
    listed: dict[str, dict[str, dict[str, Any]]] = {}
    c0 = S3()
    for b in buckets:
        try:
            items = c0.list_objects(b, a.prefix or "")
        except RuntimeError as exc:
            problems.append(f"list {b}: {exc}")
            items = []
        listed[b] = {i["key"]: i for i in items}
    exp = {(r["bucket"], r["key"]): r for r in recs}
    for b in buckets:
        for k in listed[b]:
            if (b, k) not in exp and not (a.ignore_extra and any(k.startswith(p) for p in a.ignore_extra.split(","))):
                problems.append(f"extra {b}/{k}")

    def check(r: dict[str, Any]) -> None:
        cli: S3 = getattr(tls, "c", None) or S3()
        tls.c = cli
        b, k = r["bucket"], r["key"]
        if k not in listed.get(b, {}):
            with lock:
                problems.append(f"missing {b}/{k}")
            return
        if listed[b][k]["size"] != r["size"]:
            with lock:
                problems.append(f"list-size {b}/{k} {listed[b][k]['size']} != {r['size']}")
        st, rh, body = cli.request("GET", f"/{b}/{k}")
        msgs = []
        if st != 200:
            msgs.append(f"get-status {b}/{k} {st}")
        else:
            if sha(body) != r["sha256"]:
                msgs.append(f"sha256 {b}/{k}")
            if not a.no_meta:
                if rh.get("content-type") != r["content_type"]:
                    msgs.append(f"content-type {b}/{k} got {rh.get('content-type')!r} want {r['content_type']!r}")
                got = {h[len('x-amz-meta-'):]: v for h, v in rh.items() if h.startswith("x-amz-meta-")}
                want = {kk: str(v) for kk, v in r["meta"].items()}
                # rclone adds its own mtime and btime keys; tolerate them unless --strict-meta
                if not a.strict_meta:
                    got.pop("mtime", None)
                    got.pop("btime", None)
                if got != want:
                    msgs.append(f"meta {b}/{k} got {got!r} want {want!r}")
        if msgs:
            with lock:
                problems.extend(msgs)

    t0 = time.time()
    with ThreadPoolExecutor(max_workers=a.threads) as ex:
        list(ex.map(check, recs))
    dur = time.time() - t0
    total = sum(r["size"] for r in recs)
    print(json.dumps({"checked": len(recs), "bytes": total, "seconds": round(dur, 2), "problems": len(problems),
                      "sample": problems[:a.show]}, ensure_ascii=False))
    sys.exit(1 if problems else 0)


def cmd_verify_fs(a: argparse.Namespace) -> None:
    recs = _load_manifests(a.manifest_dir)
    problems: list[str] = []
    seen: set[str] = set()
    for r in recs:
        p = os.path.join(a.root, r["bucket"], r["key"])
        seen.add(p)
        try:
            h = hashlib.sha256()
            n = 0
            with open(p, "rb") as f:
                while chunk := f.read(1 << 20):
                    h.update(chunk)
                    n += len(chunk)
        except OSError:
            problems.append(f"missing {r['bucket']}/{r['key']}")
            continue
        if n != r["size"]:
            problems.append(f"size {r['bucket']}/{r['key']}")
        if h.hexdigest() != r["sha256"]:
            problems.append(f"sha256 {r['bucket']}/{r['key']}")
    for b in sorted({r["bucket"] for r in recs}):
        for root, _, files in os.walk(os.path.join(a.root, b)):
            for fn in files:
                if os.path.join(root, fn) not in seen:
                    problems.append(f"extra {os.path.join(root, fn)[len(a.root):]}")
    print(json.dumps({"checked": len(recs), "problems": len(problems), "sample": problems[:a.show]}, ensure_ascii=False))
    sys.exit(1 if problems else 0)


def cmd_mutate(a: argparse.Namespace) -> None:
    """Change 1%, delete 1%, add 1% on the source and write the resulting manifest."""
    recs = _load_manifests(a.manifest_dir)
    rng = random.Random(a.seed)
    small = [r for r in recs if 0 < r["size"] <= 2_000_000]
    n = max(1, int(len(recs) * a.percent / 100))
    pool = small[:]
    rng.shuffle(pool)
    to_change, to_delete = pool[:n], pool[n:2 * n]
    new_recs = {(r["bucket"], r["key"]): r for r in recs}
    tenants = sorted({r["bucket"] for r in recs})
    tls = threading.local()
    lock = threading.Lock()
    log: dict[str, list[str]] = {"changed": [], "deleted": [], "added": []}

    def change(r: dict[str, Any]) -> None:
        cli: S3 = getattr(tls, "c", None) or S3()
        tls.c = cli
        gen = int(r["meta"].get("gen", "0")) + 1
        size = max(20_000, min(2_000_000, int(r["size"] * rng_local(r["key"]))))
        data = content(r["bucket"], r["key"], gen, size)
        meta = dict(r["meta"])
        meta["gen"] = str(gen)
        st, rh, body = cli.put(r["bucket"], r["key"], data, r["content_type"], meta)
        if st != 200:
            raise RuntimeError(f"change {r['key']}: {st} {body[:200]!r}")
        nr = dict(r, size=size, sha256=sha(data), meta=meta, etag=rh.get("etag", "").strip('"'))
        with lock:
            new_recs[(r["bucket"], r["key"])] = nr
            log["changed"].append(f"{r['bucket']}/{r['key']}")

    def rng_local(key: str) -> float:
        return 0.5 + random.Random(key).random()

    def delete(r: dict[str, Any]) -> None:
        cli: S3 = getattr(tls, "c", None) or S3()
        tls.c = cli
        st, _, body = cli.request("DELETE", f"/{r['bucket']}/{r['key']}")
        if st not in (200, 204):
            raise RuntimeError(f"delete {r['key']}: {st} {body[:200]!r}")
        with lock:
            new_recs.pop((r["bucket"], r["key"]), None)
            log["deleted"].append(f"{r['bucket']}/{r['key']}")

    def add(i: int) -> None:
        cli: S3 = getattr(tls, "c", None) or S3()
        tls.c = cli
        t = tenants[i % len(tenants)]
        key = f"{t}/docs/new-{a.tag}/added-{i:05d}.pdf"
        r2 = random.Random(f"{a.seed}-{i}")
        size = pick_size(r2)
        data = content(t, key, 0, size)
        meta = make_meta(t, 900000 + i, 0)
        st, rh, body = cli.put(t, key, data, "application/pdf", meta)
        if st != 200:
            raise RuntimeError(f"add {key}: {st} {body[:200]!r}")
        with lock:
            new_recs[(t, key)] = {"bucket": t, "key": key, "size": size, "sha256": sha(data),
                                  "content_type": "application/pdf", "meta": meta,
                                  "etag": rh.get("etag", "").strip('"'), "multipart": False}
            log["added"].append(f"{t}/{key}")

    with ThreadPoolExecutor(max_workers=a.threads) as ex:
        futs = [ex.submit(change, r) for r in to_change] + [ex.submit(delete, r) for r in to_delete] + \
               [ex.submit(add, i) for i in range(n)]
        for f in as_completed(futs):
            f.result()
    os.makedirs(a.out_dir, exist_ok=True)
    _write_manifests(a.out_dir, list(new_recs.values()))
    with open(os.path.join(a.out_dir, "changes.json"), "w", encoding="utf-8") as f:
        json.dump(log, f, ensure_ascii=False, indent=0)
    print(json.dumps({k: len(v) for k, v in log.items()}))


def cmd_archive_manifest(a: argparse.Namespace) -> None:
    """Expected content of the archive area after a run: objects that were changed or deleted."""
    before = {(r["bucket"], r["key"]): r for r in _load_manifests(a.before)}
    after = {(r["bucket"], r["key"]): r for r in _load_manifests(a.after)}
    out = []
    for k, r in before.items():
        if k not in after or after[k]["sha256"] != r["sha256"]:
            out.append(dict(r, bucket=a.archive_bucket, key=f"{r['bucket']}/{a.run}/{r['key']}"))
    os.makedirs(a.out_dir, exist_ok=True)
    _write_manifests(a.out_dir, out)
    print(json.dumps({"archived_expected": len(out)}))


def cmd_writer(a: argparse.Namespace) -> None:
    """Write continuously for a while and journal every operation (consistency demo).

    Each iteration creates live/w-N, rewrites the pair aaa/pair.bin then zzz/pair.bin with the same
    generation (they sort far apart, so a listing-based copy reads them at different moments),
    and deletes an older live/w-N every fifth iteration.
    """
    cli = S3()
    end = time.time() + a.seconds
    n = 0
    journal = open(a.journal, "w", encoding="utf-8")

    def rec(op: str, key: str, status: int, **kw: Any) -> None:
        journal.write(json.dumps({"t": time.time(), "op": op, "key": key, "status": status, **kw}) + "\n")

    while time.time() < end:
        n += 1
        key = f"live/w-{n:06d}.bin"
        data = content(a.bucket, key, 0, 100_000)
        st, _, _ = cli.put(a.bucket, key, data, "application/octet-stream", {"writer": "1"})
        rec("put", key, st, sha256=sha(data))
        for pk in ("aaa/pair.bin", "zzz/pair.bin"):
            data = content(a.bucket, pk, n, 200_000)
            st, _, _ = cli.put(a.bucket, pk, data, "application/octet-stream", {"gen": str(n)})
            rec("put", pk, st, sha256=sha(data), gen=n)
        if n % 5 == 0:
            victim = f"live/w-{n - 3:06d}.bin"
            st, _, _ = cli.request("DELETE", f"/{a.bucket}/{victim}")
            rec("delete", victim, st)
        journal.flush()
        time.sleep(a.interval)
    journal.close()
    print(json.dumps({"iterations": n}))


def cmd_mb(a: argparse.Namespace) -> None:
    """Create a bucket, optionally with object lock enabled. An existing bucket is not an error."""
    cli = S3()
    hdr = {"x-amz-bucket-object-lock-enabled": "true"} if a.lock else {}
    st, _, body = cli.request("PUT", f"/{a.bucket}", headers=hdr, retry=False)
    if st not in (200, 409):
        sys.exit(f"create bucket {a.bucket}: {st} {body[:200]!r}")
    print(json.dumps({"bucket": a.bucket, "status": st}))


def _lock_enabled(cli: S3, bucket: str) -> bool:
    st, _, body = cli.request("GET", f"/{bucket}", [("object-lock", "")], retry=False)
    return st == 200 and b"<ObjectLockEnabled>Enabled</ObjectLockEnabled>" in body


def cmd_lock_export(a: argparse.Namespace) -> None:
    """Write retention and legal hold of every object version (tab separated).

    key, version id, latest (1/0), mode, retain-until, legal hold. Writes nothing (and exits 0)
    when the bucket has no object lock.
    """
    cli = S3()
    if not _lock_enabled(cli, a.bucket):
        print(json.dumps({"bucket": a.bucket, "object_lock": False}))
        return
    rows = []
    for v in cli.list_versions(a.bucket):
        if v["marker"]:
            continue
        st, rh, _ = cli.request("HEAD", f"/{a.bucket}/{v['key']}", [("versionId", v["version_id"])])
        if st != 200:
            sys.exit(f"HEAD {v['key']} {v['version_id']}: {st}")
        mode = rh.get("x-amz-object-lock-mode", "")
        until = rh.get("x-amz-object-lock-retain-until-date", "")
        hold = rh.get("x-amz-object-lock-legal-hold", "")
        if mode or hold:
            rows.append((v["key"], v["version_id"], "1" if v["latest"] else "0", mode, until, hold))
    with open(a.out, "w", encoding="utf-8") as f:
        for r in rows:
            f.write("\t".join(r) + "\n")
    print(json.dumps({"bucket": a.bucket, "object_lock": True, "locked_versions": len(rows)}))


def cmd_lock_import(a: argparse.Namespace) -> None:
    """Re-apply recorded retention and legal hold to the CURRENT version of each key.

    Old versions cannot be locked again because a restore creates new versions. Retention dates
    in the past are skipped and counted.
    """
    cli = S3()
    ns = 'xmlns="http://s3.amazonaws.com/doc/2006-03-01/"'
    now = dt.datetime.now(dt.timezone.utc)
    applied = skipped_past = failed = 0
    with open(a.infile, encoding="utf-8") as f:
        for line in f:
            key, _vid, latest, mode, until, hold = (line.rstrip("\n").split("\t") + [""] * 6)[:6]
            if latest != "1":
                continue
            if mode and until:
                when = dt.datetime.fromisoformat(until.replace("Z", "+00:00"))
                if when <= now:
                    skipped_past += 1
                else:
                    body = f"<Retention {ns}><Mode>{mode}</Mode><RetainUntilDate>{until}</RetainUntilDate></Retention>"
                    st, _, _ = cli.request("PUT", f"/{a.bucket}/{key}", [("retention", "")], body=body.encode())
                    if st == 200:
                        applied += 1
                    else:
                        failed += 1
            if hold == "ON":
                body = f"<LegalHold {ns}><Status>ON</Status></LegalHold>"
                st, _, _ = cli.request("PUT", f"/{a.bucket}/{key}", [("legal-hold", "")], body=body.encode())
                if st == 200:
                    applied += 1
                else:
                    failed += 1
    print(json.dumps({"applied": applied, "skipped_past": skipped_past, "failed": failed}))
    sys.exit(1 if failed else 0)


def cmd_xattr_probe(a: argparse.Namespace) -> None:
    """Exit 0 if user.* extended attributes can be set and read back in DIR, else exit 3."""
    if os.environ.get("XATTR_PROBE_FORCE_FAIL") == "1":  # used by the drill to simulate a filesystem without xattrs
        print("xattr probe: forced failure")
        sys.exit(3)
    path = os.path.join(a.dir, f".xattr-probe-{os.getpid()}")
    try:
        with open(path, "wb") as f:
            f.write(b"x")
        setxattr, getxattr = getattr(os, "setxattr"), getattr(os, "getxattr")  # Linux only
        setxattr(path, "user.probe", b"1")
        ok = getxattr(path, "user.probe") == b"1"
    except (OSError, AttributeError) as exc:
        print(f"xattr probe failed: {exc}")
        ok = False
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    sys.exit(0 if ok else 3)


def cmd_req(a: argparse.Namespace) -> None:
    """Send one signed request and print status, selected headers and the start of the body."""
    cli = S3()
    path, _, qs = a.path.partition("?")
    query = urllib.parse.parse_qsl(qs, keep_blank_values=True)
    headers = dict(h.split(":", 1) for h in a.header)
    body = b""
    if a.body_file:
        with open(a.body_file, "rb") as f:
            body = f.read()
    elif a.body is not None:
        body = a.body.encode()
    st, rh, data = cli.request(a.method, path, query, headers, body, retry=False)
    print(f"{a.method} {a.path} -> {st}")
    for k in sorted(rh):
        if k.startswith("x-amz") or k in ("etag", "content-type", "content-length", "last-modified", "retry-after"):
            print(f"  {k}: {rh[k]}")
    if a.out:
        with open(a.out, "wb") as f:
            f.write(data)
        print(f"  body saved: {len(data)} bytes sha256={sha(data)}")
    else:
        print(data[: a.max_body].decode("utf-8", "replace"))


def cmd_put(a: argparse.Namespace) -> None:
    cli = S3()
    data = content(a.bucket, a.key, a.gen, a.size)
    meta = dict(m.split("=", 1) for m in a.meta)
    if a.part_mb:
        etag = cli.multipart_put(a.bucket, a.key, data, a.part_mb * 1024 * 1024, a.content_type, meta)
        st = 200
    else:
        st, rh, body = cli.put(a.bucket, a.key, data, a.content_type, meta)
        etag = rh.get("etag", "")
        if st != 200:
            print(body[:300].decode("utf-8", "replace"))
    print(json.dumps({"status": st, "etag": etag, "sha256": sha(data), "size": a.size}))
    sys.exit(0 if st == 200 else 1)


def cmd_ls(a: argparse.Namespace) -> None:
    cli = S3()
    items = cli.list_versions(a.bucket, a.prefix) if a.versions else cli.list_objects(a.bucket, a.prefix)
    for i in items:
        print(json.dumps(i, ensure_ascii=False))
    print(f"# {len(items)} entries", file=sys.stderr)


def cmd_get(a: argparse.Namespace) -> None:
    cli = S3()
    q = [("versionId", a.version_id)] if a.version_id else []
    st, rh, body = cli.request("GET", f"/{a.bucket}/{a.key}", q, retry=False)
    print(json.dumps({"status": st, "size": len(body), "sha256": sha(body), "content_type": rh.get("content-type"),
                      "etag": rh.get("etag"), "meta": {k[11:]: v for k, v in rh.items() if k.startswith("x-amz-meta-")}}))
    sys.exit(0 if st == 200 else 1)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    sp = p.add_subparsers(dest="cmd", required=True)

    s = sp.add_parser("seed")
    s.add_argument("--buckets", required=True)
    s.add_argument("--objects", type=int, default=20000)
    s.add_argument("--manifest-dir", required=True)
    s.add_argument("--seed", default="rustfs-drill")
    s.add_argument("--threads", type=int, default=16)
    s.add_argument("--big-mb", type=int, default=100, help="scale the four large objects (100 keeps 100-120 MiB)")
    s.set_defaults(fn=cmd_seed)

    v = sp.add_parser("verify")
    v.add_argument("--manifest-dir", required=True)
    v.add_argument("--bucket", default="")
    v.add_argument("--prefix", default="")
    v.add_argument("--threads", type=int, default=16)
    v.add_argument("--no-meta", action="store_true")
    v.add_argument("--strict-meta", action="store_true")
    v.add_argument("--ignore-extra", default="")
    v.add_argument("--show", type=int, default=15)
    v.set_defaults(fn=cmd_verify)

    vf = sp.add_parser("verify-fs")
    vf.add_argument("--manifest-dir", required=True)
    vf.add_argument("--root", required=True)
    vf.add_argument("--show", type=int, default=15)
    vf.set_defaults(fn=cmd_verify_fs)

    m = sp.add_parser("mutate")
    m.add_argument("--manifest-dir", required=True)
    m.add_argument("--out-dir", required=True)
    m.add_argument("--percent", type=float, default=1.0)
    m.add_argument("--seed", default="mutate-1")
    m.add_argument("--tag", default="r1")
    m.add_argument("--threads", type=int, default=16)
    m.set_defaults(fn=cmd_mutate)

    am = sp.add_parser("archive-manifest")
    am.add_argument("--before", required=True)
    am.add_argument("--after", required=True)
    am.add_argument("--run", required=True)
    am.add_argument("--archive-bucket", default="rustfs-backup-archive")
    am.add_argument("--out-dir", required=True)
    am.set_defaults(fn=cmd_archive_manifest)

    w = sp.add_parser("writer")
    w.add_argument("--bucket", required=True)
    w.add_argument("--seconds", type=int, default=60)
    w.add_argument("--interval", type=float, default=0.05)
    w.add_argument("--journal", required=True)
    w.set_defaults(fn=cmd_writer)

    r = sp.add_parser("req")
    r.add_argument("method")
    r.add_argument("path")
    r.add_argument("-H", "--header", action="append", default=[])
    r.add_argument("--body")
    r.add_argument("--body-file")
    r.add_argument("--out")
    r.add_argument("--max-body", type=int, default=1500)
    r.set_defaults(fn=cmd_req)

    mb = sp.add_parser("mb")
    mb.add_argument("bucket")
    mb.add_argument("--lock", action="store_true")
    mb.set_defaults(fn=cmd_mb)

    le = sp.add_parser("lock-export")
    le.add_argument("--bucket", required=True)
    le.add_argument("--out", required=True)
    le.set_defaults(fn=cmd_lock_export)

    li = sp.add_parser("lock-import")
    li.add_argument("--bucket", required=True)
    li.add_argument("--in", dest="infile", required=True)
    li.set_defaults(fn=cmd_lock_import)

    xp = sp.add_parser("xattr-probe")
    xp.add_argument("dir")
    xp.set_defaults(fn=cmd_xattr_probe)

    pu = sp.add_parser("put")
    pu.add_argument("bucket")
    pu.add_argument("key")
    pu.add_argument("--size", type=int, default=50_000)
    pu.add_argument("--gen", type=int, default=0)
    pu.add_argument("--content-type", default="application/octet-stream")
    pu.add_argument("--meta", action="append", default=[])
    pu.add_argument("--part-mb", type=int, default=0)
    pu.set_defaults(fn=cmd_put)

    ls = sp.add_parser("ls")
    ls.add_argument("bucket")
    ls.add_argument("--prefix", default="")
    ls.add_argument("--versions", action="store_true")
    ls.set_defaults(fn=cmd_ls)

    g = sp.add_parser("get")
    g.add_argument("bucket")
    g.add_argument("key")
    g.add_argument("--version-id", default="")
    g.set_defaults(fn=cmd_get)

    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
