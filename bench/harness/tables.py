"""Compact tables for SUMMARY.md from one paired run (paired.sh or item6.sh).

Usage: tables.py RUN_DIR > TABLES.md

For every cell it prints the reference's absolute numbers and, for each other variant, the paired
throughput ratio with its 95 percent bootstrap interval, the paired latency deltas (p50, p99, p99.9)
and the server CPU per operation. Suites that compare two non-reference variants get extra tables:
  item4  SSE-S3 cost inside each durability mode (strict-s3 over strict, and so on)
  item5  added latency per KMS delay step, and the Transit-alone ceiling
  item1  cost split: SSE-S3 minus SSE-C isolates the key server round trip, SSE-C minus none the cipher
"""

import math
import os
import random
import statistics
import sys
from typing import Any

import paired as pr
import summarize as sm

Json = dict[str, Any]


def f(x: float | None, d: int = 2) -> str:
    return pr.f(x, d)


def ci(vals: list[float], rng: random.Random, d: int = 3) -> str:
    if not vals:
        return "-"
    s = pr.Stat(vals, rng)
    return f"{f(s.med, d)} [{f(s.lo, d)}, {f(s.hi, d)}]"


def med(vals: list[float], d: int = 2) -> str:
    return f(statistics.median(vals), d) if vals else "-"


def cell_order(cid: str) -> tuple[str, str, float, int]:
    kind, wl, size, conc = pr.parse_cid(cid)
    return (kind, wl, pr.size_mib(size), conc)


def flags_of(blocks: list[dict[str, Json]], v: str) -> list[str]:
    out = sorted({fl for b in blocks if v in b for fl in b[v].get("flags", [])})
    return out


def main_table(data: dict[str, dict[str, Any]], rng: random.Random) -> list[str]:
    lines: list[str] = []
    for cid in sorted(data, key=cell_order):
        ent = data[cid]
        kind, wl, size, conc = pr.parse_cid(cid)
        if kind == "transit":
            continue
        ref: str = ent["ref"]
        blocks: list[dict[str, Json]] = ent["blocks"]
        variants = [v for v in ent["variants"] if any(v in b for b in blocks)]
        retried = sum(1 for a in ent["attempts"] if a > 0)
        kept = [s for s in ent["status"] if s.startswith("kept")]
        lines.append(f"#### {kind} {wl} {size}, concurrency {conc}\n")
        note = f"{len(blocks)} blocks"
        if retried:
            note += f", {retried} repeated after contention"
        if kept:
            note += f", {len(kept)} kept after all retries (flagged)"
        lines.append(note + ".\n")
        lines.append("| variant | ops/s (median) | MiB/s | ratio to " + ref + " [95% CI] | p50 ms (delta) | p99 ms (delta) "
                     "| p99.9 ms (delta) | server CPU ms/op | KMS cores | flags |")
        lines.append("|---|---|---|---|---|---|---|---|---|---|")
        for v in variants:
            ops = pr.abs_values(blocks, v, "ops_per_s")
            mib = pr.abs_values(blocks, v, "mib_per_s")
            lat = {k: pr.abs_values(blocks, v, k) for k in pr.LAT_KEYS}
            cpu = pr.abs_values(blocks, v, "cpu_ms_per_op")
            kms = pr.abs_values(blocks, v, "kms_cores")
            fl = flags_of(blocks, v)
            if v == ref:
                lines.append(f"| {v} (ref) | {med(ops, 1)} | {med(mib, 1)} | 1 | {med(lat['p50'])} | {med(lat['p99'])} | "
                             f"{med(lat['p999'])} | {med(cpu, 3)} | {med(kms, 3)} | {','.join(fl) or '-'} |")
            else:
                r = pr.pair_values(blocks, ref, v, "ops_per_s", "ratio")
                dl = {k: pr.pair_values(blocks, ref, v, k, "diff") for k in pr.LAT_KEYS}
                if r and pr.Stat(r, rng).cov > 0.10:
                    fl.append("noisy_ratio")
                lines.append(f"| {v} | {med(ops, 1)} | {med(mib, 1)} | {ci(r, rng)} | {med(lat['p50'])} ({med(dl['p50'])}) | "
                             f"{med(lat['p99'])} ({med(dl['p99'])}) | {med(lat['p999'])} ({med(dl['p999'])}) | "
                             f"{med(cpu, 3)} | {med(kms, 3)} | {','.join(fl) or '-'} |")
        extras = [v for v in variants if any("hs_p50_ms" in b.get(v, {}) for b in blocks)]
        if extras:
            lines.append("")
            lines.append("| variant | key exchange groups seen | handshake p50 ms | p99 ms | p99.9 ms | bytes client to server | "
                         "bytes server to client | resumed share |")
            lines.append("|---|---|---|---|---|---|---|---|")
            for v in extras:
                cells = [b[v] for b in blocks if v in b]
                groups = sorted({g for c in cells for g in c.get("groups", {})})

                def col(key: str, cs: list[Json] = cells) -> list[float]:
                    return [float(c[key]) for c in cs if key in c]

                res = [float(c.get("resumed", 0)) / float(c["ops"]) for c in cells if c.get("ops")]
                lines.append(f"| {v} | {','.join(groups)} | {med(col('hs_p50_ms'))} | {med(col('hs_p99_ms'))} | "
                             f"{med(col('hs_p999_ms'))} | {med(col('hs_bytes_client_to_server'), 0)} | "
                             f"{med(col('hs_bytes_server_to_client'), 0)} | {med(res, 2)} |")
        lines.append("")
    return lines


def cross_table(data: dict[str, dict[str, Any]], rng: random.Random, pairs: list[tuple[str, str, str]],
                title: str, text: str) -> list[str]:
    """Ratios and deltas between two arbitrary variants of the same block (b over a)."""
    rows: list[str] = []
    for cid in sorted(data, key=cell_order):
        kind, wl, size, conc = pr.parse_cid(cid)
        blocks = data[cid]["blocks"]
        for a, b, label in pairs:
            if not any(a in x and b in x for x in blocks):
                continue
            r = pr.pair_values(blocks, a, b, "ops_per_s", "ratio")
            d50 = pr.pair_values(blocks, a, b, "p50", "diff")
            d99 = pr.pair_values(blocks, a, b, "p99", "diff")
            dc = pr.pair_values(blocks, a, b, "cpu_ms_per_op", "diff")
            rows.append(f"| {wl} {size} c{conc} | {label} | {len(r)} | {ci(r, rng)} | {med(d50)} | {med(d99)} | {med(dc, 3)} |")
    if not rows:
        return []
    return [f"### {title}\n", text + "\n",
            "| cell | comparison | pairs | throughput ratio [95% CI] | p50 delta ms | p99 delta ms | server CPU delta ms/op |",
            "|---|---|---|---|---|---|---|", *rows, ""]


def transit_table(data: dict[str, dict[str, Any]]) -> list[str]:
    rows: list[str] = []
    for cid in sorted(data, key=cell_order):
        kind, op, _size, conc = pr.parse_cid(cid)
        if kind != "transit":
            continue
        cells = [b["bao"] for b in data[cid]["blocks"] if "bao" in b and "errors" not in b["bao"].get("flags", [])]
        if not cells:
            rows.append(f"| {op} | {conc} | 0 | - | - | - | - | - |")
            continue

        def col(key: str, cs: list[Json] = cells) -> list[float]:
            return [float(c[key]) for c in cs if c.get(key) is not None and not math.isnan(float(c[key]))]

        cores = [c["resources"]["server_cpu_cores_avg"] for c in cells if c.get("resources")]
        per_op = [c["resources"]["server_cpu_cores_avg"] / float(c["ops_per_s"]) * 1000 for c in cells
                  if c.get("resources") and c.get("ops_per_s")]
        rows.append(f"| {op} | {conc} | {len(cells)} | {med(col('ops_per_s'), 0)} | {med(col('lat_p50_ms'), 3)} | "
                    f"{med(col('lat_p99_ms'), 3)} | {med(cores, 2)} | {med(per_op, 3)} |")
    if not rows:
        return []
    return ["### OpenBao Transit alone\n",
            "oha against the Transit API over TLS, 32 byte plaintext (the size of a data key), the token of the "
            "RustFS policy. One request per operation, keep-alive connections. Median over repetitions.\n",
            "| operation | concurrency | reps | ops/s | p50 ms | p99 ms | key server cores in use | key server CPU ms/op |",
            "|---|---|---|---|---|---|---|---|", *rows, ""]


def host_facts(run_dir: str) -> list[str]:
    out: list[str] = []
    run = sm.read_env(os.path.join(run_dir, "run.txt"))
    st = sm.read_env(os.path.join(run_dir, "storage.txt"))
    out.append("| fact | value |")
    out.append("|---|---|")
    for k in ("started_utc", "finished_utc", "load_at_start", "load_at_end", "duration_s", "warmup_s", "reps",
              "server_ncpu", "client_ncpu", "kms_ncpu", "server_mem_limit", "container_extra_args"):
        if k in run:
            out.append(f"| {k} | {run[k]} |")
    for k, v in st.items():
        out.append(f"| storage {k} | {v} |")
    try:
        with open(os.path.join(run_dir, "fsprobe.json"), encoding="utf-8") as fh:
            out.append(f"| fsync probe (4 KiB writes) | {fh.read().strip()} |")
    except OSError:
        pass
    idle = {k: v for k, v in run.items() if k.startswith("idle_cores_")}
    if idle:
        out.append("| idle server cores | " + ", ".join(f"{k[11:]}={v}" for k, v in idle.items()) + " |")
    out.append("")
    return out


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    run_dir = sys.argv[1]
    rng = random.Random(11)
    data = pr.collect(run_dir)
    run = sm.read_env(os.path.join(run_dir, "run.txt"))
    suite = run.get("suite", "?")
    discarded = len(os.listdir(os.path.join(run_dir, "discarded"))) if os.path.isdir(os.path.join(run_dir, "discarded")) else 0
    lines = [f"## {suite} on {run.get('host_label', '?')}\n", f"Discarded and repeated blocks: {discarded}.\n"]
    lines.extend(host_facts(run_dir))
    lines.extend(main_table(data, rng))
    if suite == "item1":
        lines.extend(cross_table(
            data, rng, [("sse-c", "sse-s3", "sse-s3 over sse-c"), ("none", "sse-c", "sse-c over none")],
            "Cipher and key server, separated",
            "SSE-C does the same AES-GCM work on the data as SSE-S3 but needs no key server: the key comes "
            "with the request. So sse-c over none is the cipher (plus the key handling of SSE-C), and sse-s3 "
            "over sse-c is what the key server round trip adds on top."))
    if suite == "item4":
        lines.extend(cross_table(
            data, rng, [("strict", "strict-s3", "strict: sse-s3 over none"), ("relaxed", "relaxed-s3", "relaxed: sse-s3 over none"),
                        ("nosync", "nosync-s3", "none: sse-s3 over none"), ("strict", "relaxed", "relaxed over strict"),
                        ("strict", "nosync", "durability none over strict")],
            "Encryption cost inside each durability mode",
            "Each row pairs two variants of the same block. The question is whether the SSE-S3 cost is "
            "visible next to the fsync cost, and how it changes when fsync goes away."))
    if suite == "item5":
        lines.extend(cross_table(
            data, rng, [("direct", "d0", "proxy, 0 ms over direct"), ("d0", "d1", "1 ms over 0 ms"),
                        ("d0", "d5", "5 ms over 0 ms"), ("d0", "d20", "20 ms over 0 ms")],
            "Effect of each added KMS round trip delay",
            "Pairs against the proxy with no delay, so the proxy's own cost cancels. The p50 delta should "
            "grow by about the added delay once per KMS call on the request path."))
        lines.extend(transit_table(data))
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
