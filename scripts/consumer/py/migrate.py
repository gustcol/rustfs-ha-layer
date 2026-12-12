"""Seed, change and compare two S3 buckets. Standard library only (uses s3admin.py for SigV4).

  migrate.py seed N            fill side A with N objects: mixed sizes up to 10 MiB, tipo metadata, content types, awkward keys
  migrate.py mutate A|B ADD MODIFY DELETE   add, overwrite and delete objects on one side (simulates writes after a sync)
  migrate.py verify            compare every object on A and B; prints one line: MIGRATION-VERIFY PASS|FAIL ...
  migrate.py corrupt B KEYS    change the metadata of one object on B (to prove that verify notices)

Sides are described by environment: A_ENDPOINT, A_BUCKET, A_ENV (file with S3_ACCESS_KEY / S3_SECRET_KEY lines) and the
same with the B_ prefix; optional A_CA, B_CA. Verify compares: key set, size, SHA-256 of the downloaded content,
user metadata (x-amz-meta-*, except the keys in VERIFY_IGNORE_META, default mtime,atime,btime which rclone writes) and Content-Type. Keys used by seed and mutate start with mig/ (prefix MIG_PREFIX).
"""
from __future__ import annotations

import hashlib
import os
import random
import sys
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import unquote_plus

sys.path.insert(0, "/init")
from s3admin import Client  # noqa: E402

PREFIX = os.environ.get("MIG_PREFIX", "mig/")
# rclone adds its own modification-time keys to every object it uploads; they are not application metadata
IGNORE_META = set(os.environ.get("VERIFY_IGNORE_META", "mtime,atime,btime").split(","))
TYPES = ["application/pdf", "image/png", "application/json", "text/plain; charset=utf-8", "application/octet-stream",
         "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "image/jpeg", "application/zip", "text/csv"]
TIPOS = ["documento", "imagem", "relatorio", "anexo", "contrato", "nota-fiscal"]
AWKWARD = ["space in name.pdf", "ação/relatório 2026 (final).pdf", "plus+sign&and=equals.txt", "percent%20literal%.bin", "semi;colon,comma.txt",
           "dots.in.name..txt", "trailing.dot.", ".hidden", "UPPER/Mixed Case.TXT", "日本語/ファイル.txt", "emoji-😀.txt", "a/b/c/d/e/f/g/h/i/j/deep.bin",
           "tilde~and_underscore-dash.txt", "at@sign#hash$dollar.txt", "quote'single.txt", 'quote"double.txt', "paren(1)[2]{3}.txt",
           "x" * 480 + ".long", "colon:name.txt", "star*question?.txt", "pipe|bar.txt", "angle<>.txt", "backslash\\name.txt"]


def side(p: str) -> tuple[Client, str]:
    env = dict(line.split("=", 1) for line in open(os.environ[f"{p}_ENV"], encoding="utf-8").read().split() if "=" in line)
    c = Client(os.environ[f"{p}_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"], os.environ.get(f"{p}_CA", ""), timeout=120)
    return c, os.environ[f"{p}_BUCKET"]


def content(key: str, size: int, gen: int = 0) -> bytes:
    seed = hashlib.sha256(f"{key}/{gen}".encode()).digest()
    return (seed * (size // 32 + 1))[:size]


def meta_headers(tipo: str, ctype: str) -> dict[str, str]:
    return {"content-type": ctype, "x-amz-meta-tipo": tipo}


def pick_size(rng: random.Random) -> int:
    r = rng.random()
    if r < 0.03:
        return 0
    if r < 0.80:
        return rng.randint(1, 100_000)
    if r < 0.97:
        return rng.randint(100_000, 2_000_000)
    return rng.randint(5_000_000, 10_485_760)


REJECTED: list[str] = []


def put(c: Client, b: str, key: str, data: bytes, tipo: str, ctype: str) -> bool:
    r = c.request("PUT", f"/{b}/{key}", body=data, headers=meta_headers(tipo, ctype))
    if r.status != 200:
        REJECTED.append(f"{key[:60]} -> {r.status} {r.error_code()}")
        return False
    return True


def list_keys(c: Client, b: str) -> list[str]:
    keys: list[str] = []
    token = ""
    while True:
        q = {"list-type": "2", "prefix": PREFIX, "encoding-type": "url", "max-keys": "1000"}
        if token:
            q["continuation-token"] = token
        r = c.request("GET", f"/{b}", q)
        if r.status != 200:
            raise SystemExit(f"list -> {r.status} {r.error_code()}")
        root = ET.fromstring(r.body)
        ns = {"s": root.tag.split("}")[0].strip("{")}
        for k in root.findall("s:Contents/s:Key", ns):
            keys.append(unquote_plus(k.text or ""))
        nxt = root.find("s:NextContinuationToken", ns)
        if root.findtext("s:IsTruncated", default="false", namespaces=ns) == "true" and nxt is not None:
            token = nxt.text or ""
        else:
            return keys


def seed(n: int) -> int:
    c, b = side("A")
    rng = random.Random(20261212)
    keys = [f"{PREFIX}awkward/{a}" for a in AWKWARD]
    keys += [f"{PREFIX}{rng.choice(['2024','2025','2026'])}/{rng.randint(1,12):02d}/doc-{i:05d}.{rng.choice(['pdf','png','json','bin','txt'])}" for i in range(n - len(keys))]
    plan = [(k, pick_size(rng), rng.choice(TYPES), rng.choice(TIPOS)) for k in keys]
    # make sure the extremes exist
    plan[0] = (plan[0][0], 0, plan[0][2], plan[0][3])
    plan[1] = (plan[1][0], 10 * 1024 * 1024, plan[1][2], plan[1][3])
    with ThreadPoolExecutor(16) as ex:
        list(ex.map(lambda p: put(c, b, p[0], content(p[0], p[1]), p[3], p[2]), plan))
    for r in REJECTED:
        print("rejected by the source:", r)
    total = sum(p[1] for p in plan)
    print(f"seeded {len(plan)} objects, {total / 1048576:.0f} MiB, largest {max(p[1] for p in plan)} bytes, {len(set(p[2] for p in plan))} content types")
    return 0


def mutate(which: str, add: int, modify: int, delete: int) -> int:
    c, b = side(which)
    keys = sorted(list_keys(c, b))
    rng = random.Random(len(keys) * 7 + add)
    for i in range(add):
        k = f"{PREFIX}post/{which}-new-{rng.randint(0, 10**9)}-{i}.bin"
        put(c, b, k, content(k, rng.randint(1, 300_000)), "novo", "application/octet-stream")
    for k in rng.sample(keys, modify):
        put(c, b, k, content(k, rng.randint(1, 300_000), gen=1), "alterado", "text/plain")
    for k in rng.sample(keys, delete):
        c.request("DELETE", f"/{b}/{k}")
    print(f"side {which}: added {add}, modified {modify}, deleted {delete}")
    return 0


def describe(c: Client, b: str, key: str) -> tuple[int, str, dict[str, str], str]:
    r = c.request("GET", f"/{b}/{key}")
    if r.status != 200:
        return -r.status, "", {}, ""
    meta = {k: v for k, v in r.headers.items() if k.startswith("x-amz-meta-") and k[len("x-amz-meta-"):] not in IGNORE_META}
    return len(r.body), hashlib.sha256(r.body).hexdigest(), meta, r.headers.get("content-type", "")


def verify() -> int:
    ca, ba = side("A")
    cb, bb = side("B")
    ka, kb = list_keys(ca, ba), list_keys(cb, bb)
    sa, sb = set(ka), set(kb)
    problems: list[str] = []
    for k in sorted(sa - sb)[:20]:
        problems.append(f"only on A: {k[:80]}")
    for k in sorted(sb - sa)[:20]:
        problems.append(f"only on B: {k[:80]}")
    common = sorted(sa & sb)
    mism = {"size": 0, "sha256": 0, "metadata": 0, "content-type": 0}

    def cmp(k: str) -> list[str]:
        a = describe(ca, ba, k)
        b = describe(cb, bb, k)
        out = []
        if a[0] != b[0]:
            out.append("size")
        if a[1] != b[1]:
            out.append("sha256")
        if a[2] != b[2]:
            out.append("metadata")
        if a[3] != b[3]:
            out.append("content-type")
        for kind in out:
            problems.append(f"{kind} differs: {k[:80]} A={a[0]},{a[2]},{a[3]} B={b[0]},{b[2]},{b[3]}")
        return out

    with ThreadPoolExecutor(16) as ex:
        for res in ex.map(cmp, common):
            for kind in res:
                mism[kind] += 1
    ok = not problems
    for p in problems[:10]:
        print("  ", p)
    print(f"MIGRATION-VERIFY {'PASS' if ok else 'FAIL'} objects_a={len(ka)} objects_b={len(kb)} compared={len(common)} "
          f"missing_on_b={len(sa - sb)} extra_on_b={len(sb - sa)} size_diff={mism['size']} sha256_diff={mism['sha256']} "
          f"metadata_diff={mism['metadata']} content_type_diff={mism['content-type']}")
    return 0 if ok else 1


def corrupt(which: str) -> int:
    c, b = side(which)
    k = sorted(list_keys(c, b))[5]
    d = c.request("GET", f"/{b}/{k}")
    put(c, b, k, d.body, "corrompido", d.headers.get("content-type", "application/octet-stream"))
    print("changed the tipo of", k)
    return 0


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "seed":
        sys.exit(seed(int(sys.argv[2])))
    if cmd == "mutate":
        sys.exit(mutate(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])))
    if cmd == "verify":
        sys.exit(verify())
    if cmd == "corrupt":
        sys.exit(corrupt(sys.argv[2]))
    sys.exit(2)
