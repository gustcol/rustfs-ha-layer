"""Cell summaries, block checks and the paired report for paired.sh runs.

Usage:
    paired.py conncell DIR            summarize one connbench or similar cell (called by paired.sh)
    paired.py blockcheck DIR CORES    print "ok" or the reasons a block must be repeated
    paired.py report RUN_DIR          write PAIRED.md and paired.json for a finished run

Layout of a run: RUN_DIR/cells/<cell>_r<rep>/block.txt and RUN_DIR/cells/<cell>_r<rep>/<variant>/cell.json.
A "pair" is one block: the reference variant and another variant measured back to back in the
same repetition. All ratios are computed inside a block, then summarized over the blocks: median,
a 95 percent bootstrap interval of the median, and the range.
"""

import json
import math
import os
import random
import statistics
import sys
from typing import Any

import summarize as sm

Json = dict[str, Any]

LAT_KEYS = ("p50", "p99", "p999")


# ---------------------------------------------------------------- cell summaries
def kms_cores(cell_dir: str, window: list[float] | None) -> float | None:
    """Average cores used by the key server over the measured window, from kms_samples.txt."""
    path = os.path.join(cell_dir, "kms_samples.txt")
    rows: list[tuple[float, float]] = []
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) == 2:
                    rows.append((float(parts[0]), float(parts[1])))
    except (OSError, ValueError):
        return None
    if window:
        inside = [r for r in rows if window[0] <= r[0] <= window[1]]
        if len(inside) >= 2:
            rows = inside
    if len(rows) < 2:
        return None
    dt = rows[-1][0] - rows[0][0]
    return (rows[-1][1] - rows[0][1]) / 1e6 / dt if dt > 0 else None


def conncell(cell_dir: str) -> int:
    meta = sm.read_env(os.path.join(cell_dir, "meta.txt"))
    try:
        with open(os.path.join(cell_dir, "conn.json"), encoding="utf-8") as fh:
            raw: Json = json.load(fh)
    except (OSError, ValueError):
        raw = {}
    result: Json = {"tool": "connbench"}
    flags: list[str] = []
    if not raw:
        flags.extend(["errors", "no_data"])
    else:
        for k, v in raw.items():
            result[k] = v
        result["errors_total"] = int(raw.get("errors", 0))
        result["errors_in_window"] = result["errors_total"]
        result["mib_per_s"] = float(raw.get("bytes", 0)) / 2**20 / float(meta["duration_s"])
        for name in ("p50", "p90", "p99", "p999"):
            result[f"lat_{name}_ms"] = raw.get(f"lat_{name}_ms")
        expected = meta.get("tls_group_expected", "none")
        groups: dict[str, int] = raw.get("groups", {})
        if any(g != expected for g in groups):
            flags.append("group_mismatch")
    window = result.get("window_epoch")
    samples = sm.read_samples(os.path.join(cell_dir, "samples.txt"))
    t0, t1 = (window[0], window[1]) if window else (0.0, 0.0)
    res = sm.resource_stats(samples, t0, t1, meta, window is None)
    result["resources"] = res
    if res and result.get("ops_per_s"):
        result["server_cpu_ms_per_op"] = res["server_cpu_cores_avg"] / float(result["ops_per_s"]) * 1000.0
    if result.get("errors_total", 0) or meta.get("client_exit", "0") != "0":
        flags.append("errors")
    if res and res.get("client_cpu_util", 0) > sm.CLIENT_CPU_LIMIT:
        flags.append("client_cpu_over_70")
    if meta.get("contended") == "1":
        flags.append("contended")
    result["flags"] = flags
    result["meta"] = meta
    with open(os.path.join(cell_dir, "cell.json"), "w", encoding="utf-8") as fh:
        json.dump(result, fh, indent=1, sort_keys=True, default=str)
        fh.write("\n")
    return 0


def load_cell(path: str) -> Json | None:
    try:
        with open(os.path.join(path, "cell.json"), encoding="utf-8") as fh:
            cell: Json = json.load(fh)
    except (OSError, ValueError):
        return None
    cell["kms_cores_avg"] = kms_cores(path, cell.get("window_epoch"))
    ops = float(cell.get("ops_per_s", 0) or 0)
    res = cell.get("resources") or {}
    if res and ops > 0 and "server_cpu_ms_per_op" not in cell:
        cell["server_cpu_ms_per_op"] = res["server_cpu_cores_avg"] / ops * 1000.0
    return cell


def read_block(path: str) -> dict[str, str]:
    return sm.read_env(os.path.join(path, "block.txt"))


def cell_problems(cell: Json, thr: float) -> list[str]:
    out: list[str] = []
    meta: dict[str, str] = cell.get("meta", {})
    res: Json = cell.get("resources") or {}
    if meta.get("contended") == "1":
        out.append("pre_busy")
    if res.get("other_tenants_busy_server_cores", 0.0) > thr:
        out.append("tenants_on_server_cores")
    if res.get("other_tenants_busy_client_cores", 0.0) > thr:
        out.append("tenants_on_client_cores")
    flags: list[str] = cell.get("flags", [])
    if "errors" in flags or "no_data" in flags:
        out.append("errors")
    if "group_mismatch" in flags:
        out.append("group_mismatch")
    expected = meta.get("tls_group_expected", "none")
    probe = meta.get("tls_group_probe", "none")
    if meta.get("kind") == "warp" and expected != probe:
        out.append(f"group_probe_{probe}_expected_{expected}")
    return out


def blockcheck(block_dir: str, thr: float) -> int:
    reasons: list[str] = []
    for name in sorted(os.listdir(block_dir)):
        p = os.path.join(block_dir, name)
        if not os.path.isdir(p):
            continue
        cell = load_cell(p)
        if cell is None:
            reasons.append(f"{name}:no_cell")
            continue
        reasons.extend(f"{name}:{r}" for r in cell_problems(cell, thr))
    print("ok" if not reasons else ",".join(reasons))
    return 0


# ---------------------------------------------------------------- statistics
def median_ci(vals: list[float], rng: random.Random, n: int = 5000) -> tuple[float, float]:
    if len(vals) < 2:
        return (vals[0], vals[0]) if vals else (math.nan, math.nan)
    meds = sorted(statistics.median(rng.choices(vals, k=len(vals))) for _ in range(n))
    return meds[int(0.025 * n)], meds[int(0.975 * n) - 1]


class Stat:
    def __init__(self, vals: list[float], rng: random.Random) -> None:
        vals = [v for v in vals if v is not None and not math.isnan(v)]
        self.n = len(vals)
        if not vals:
            self.med = self.lo = self.hi = self.vmin = self.vmax = math.nan
            self.cov = math.nan
            return
        self.med = statistics.median(vals)
        self.lo, self.hi = median_ci(vals, rng)
        self.vmin, self.vmax = min(vals), max(vals)
        mean = statistics.fmean(vals)
        self.cov = statistics.stdev(vals) / mean if len(vals) > 1 and mean else 0.0

    def js(self) -> Json:
        return {"n": self.n, "median": self.med, "ci_lo": self.lo, "ci_hi": self.hi,
                "min": self.vmin, "max": self.vmax, "cov": self.cov}


def f(x: float | None, d: int = 2) -> str:
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return "-"
    if abs(x) >= 1000:
        return f"{x:,.0f}"
    return f"{x:.{d}f}"


def ratio_str(s: Stat, d: int = 3) -> str:
    return f"{f(s.med, d)} [{f(s.lo, d)}, {f(s.hi, d)}]"


# ---------------------------------------------------------------- report
def metric(cell: Json, key: str) -> float | None:
    if key == "cpu_ms_per_op":
        v = cell.get("server_cpu_ms_per_op")
    elif key == "core_s_per_gib":
        v = cell.get("server_core_s_per_gib")
    elif key == "kms_cores":
        v = cell.get("kms_cores_avg")
    elif key in ("p50", "p90", "p99", "p999"):
        v = cell.get(f"lat_{key}_ms")
    else:
        v = cell.get(key)
    return None if v is None else float(v)


def collect(run_dir: str) -> dict[str, dict[str, Any]]:
    """cell id -> {"ref": name, "variants": [...], "blocks": [{variant: cell}], "status": [...]}"""
    root = os.path.join(run_dir, "cells")
    out: dict[str, dict[str, Any]] = {}
    for name in sorted(os.listdir(root)):
        bdir = os.path.join(root, name)
        if not os.path.isdir(bdir):
            continue
        cid = name.rsplit("_r", 1)[0]
        info = read_block(bdir)
        cells: dict[str, Json] = {}
        for v in sorted(os.listdir(bdir)):
            if os.path.isdir(os.path.join(bdir, v)):
                c = load_cell(os.path.join(bdir, v))
                if c is not None:
                    cells[v] = c
        if not cells:
            continue
        ref = info.get("ref", "")
        if not ref:
            # Transit-alone cells have no block file: one variant "bao"
            ref = next(iter(cells))
        ent = out.setdefault(cid, {"ref": ref, "variants": info.get("variants", ref).split(","),
                                    "blocks": [], "status": [], "attempts": []})
        ent["blocks"].append(cells)
        ent["status"].append(info.get("status", "ok"))
        ent["attempts"].append(int(info.get("attempt", "0") or 0))
    return out


def pair_values(blocks: list[dict[str, Json]], ref: str, var: str, key: str, mode: str) -> list[float]:
    """mode: ratio (var/ref) or diff (var-ref); only blocks where both sides are valid."""
    vals: list[float] = []
    for b in blocks:
        a, c = b.get(ref), b.get(var)
        if a is None or c is None:
            continue
        if "errors" in a.get("flags", []) or "errors" in c.get("flags", []):
            continue
        x, y = metric(a, key), metric(c, key)
        if x is None or y is None or math.isnan(x) or math.isnan(y):
            continue
        if mode == "ratio":
            if x == 0:
                continue
            vals.append(y / x)
        else:
            vals.append(y - x)
    return vals


def abs_values(blocks: list[dict[str, Json]], var: str, key: str) -> list[float]:
    out: list[float] = []
    for b in blocks:
        c = b.get(var)
        if c is None or "errors" in c.get("flags", []):
            continue
        x = metric(c, key)
        if x is not None and not math.isnan(x):
            out.append(x)
    return out


def parse_cid(cid: str) -> tuple[str, str, str, int]:
    """Cell ids are kind_workload_size_cN; the Transit-alone cells have no size (kind_op_cN)."""
    parts = cid.split("_")
    if len(parts) == 3:
        return parts[0], parts[1], "32B", int(parts[2][1:])
    kind, wl, size, c = parts
    return kind, wl, size, int(c[1:])


def size_mib(size: str) -> float:
    if size.endswith("KiB"):
        return int(size[:-3]) / 1024
    if size.endswith("MiB"):
        return float(int(size[:-3]))
    if size.endswith("GiB"):
        return int(size[:-3]) * 1024.0
    if size.endswith("B"):
        return int(size[:-1]) / 2**20
    return math.nan


def lin_fit(xs: list[float], ys: list[float]) -> tuple[float, float]:
    mx, my = statistics.fmean(xs), statistics.fmean(ys)
    sxx = sum((x - mx) ** 2 for x in xs)
    if sxx == 0:
        return my, 0.0
    slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys, strict=True)) / sxx
    return my - slope * mx, slope


def variant_json(blocks: list[dict[str, Json]], ref: str, v: str, rng: random.Random) -> Json:
    """All statistics of one variant, as a JSON-ready dict (also used for the markdown rows)."""
    out: Json = {"ops_per_s": Stat(abs_values(blocks, v, "ops_per_s"), rng).js(),
                 "mib_per_s": Stat(abs_values(blocks, v, "mib_per_s"), rng).js(),
                 "lat_abs": {k: Stat(abs_values(blocks, v, k), rng).js() for k in LAT_KEYS},
                 "cpu_ms_per_op": Stat(abs_values(blocks, v, "cpu_ms_per_op"), rng).js(),
                 "core_s_per_gib": Stat(abs_values(blocks, v, "core_s_per_gib"), rng).js(),
                 "kms_cores": Stat(abs_values(blocks, v, "kms_cores"), rng).js()}
    flags = sorted({fl for b in blocks if v in b for fl in b[v].get("flags", [])})
    if v != ref:
        r = Stat(pair_values(blocks, ref, v, "ops_per_s", "ratio"), rng)
        out["ratio_ops"] = r.js()
        out["lat_delta_ms"] = {k: Stat(pair_values(blocks, ref, v, k, "diff"), rng).js() for k in LAT_KEYS}
        out["lat_ratio"] = {k: Stat(pair_values(blocks, ref, v, k, "ratio"), rng).js() for k in LAT_KEYS}
        out["cpu_ratio"] = Stat(pair_values(blocks, ref, v, "cpu_ms_per_op", "ratio"), rng).js()
        out["cpu_delta_ms_per_op"] = Stat(pair_values(blocks, ref, v, "cpu_ms_per_op", "diff"), rng).js()
        out["core_s_per_gib_ratio"] = Stat(pair_values(blocks, ref, v, "core_s_per_gib", "ratio"), rng).js()
        out["core_s_per_gib_delta"] = Stat(pair_values(blocks, ref, v, "core_s_per_gib", "diff"), rng).js()
        if r.n and r.cov > 0.10:
            flags.append("noisy_ratio_cov_over_10pct")
    # extras that only some tools report (connbench)
    extras: Json = {}
    for key in ("hs_p50_ms", "hs_p99_ms", "hs_p999_ms", "hs_bytes_client_to_server", "hs_bytes_server_to_client"):
        vals = [float(b[v][key]) for b in blocks if v in b and key in b[v]]
        if vals:
            extras[key] = Stat(vals, rng).js()
    if extras:
        out["extras"] = extras
    seen: set[str] = set()
    for b in blocks:
        if v in b:
            seen.update(b[v].get("groups", {}).keys())
            if b[v].get("meta", {}).get("tls_group_probe"):
                seen.add("probe:" + str(b[v]["meta"]["tls_group_probe"]))
    out["groups_seen"] = sorted(seen)
    out["flags"] = flags
    return out


def s_med(d: Json, fmt_digits: int = 2) -> str:
    return f(d.get("median"), fmt_digits)


def s_ci(d: Json, digits: int = 3) -> str:
    return f"{f(d.get('median'), digits)} [{f(d.get('ci_lo'), digits)}, {f(d.get('ci_hi'), digits)}]"


def cell_table(ref: str, variants: list[str], vj: dict[str, Json]) -> list[str]:
    rows = ["| variant | pairs | ops/s median (range) | ops/s ratio, median [95% CI] (range) | p50 ms (delta) | "
            "p99 ms (delta) | p99.9 ms (delta) | server cpu ms/op (ratio) | KMS cores | groups | flags |",
            "|---|---|---|---|---|---|---|---|---|---|---|"]
    for v in variants:
        j = vj[v]
        o = j["ops_per_s"]
        la = j["lat_abs"]
        base = f"{f(o['median'])} ({f(o['min'])} to {f(o['max'])})"
        grp = ",".join(j["groups_seen"]) or "-"
        fl = ",".join(j["flags"]) or "-"
        if v == ref:
            rows.append(f"| {v} (ref) | {o['n']} | {base} | 1 | {s_med(la['p50'])} | {s_med(la['p99'])} | "
                        f"{s_med(la['p999'])} | {s_med(j['cpu_ms_per_op'], 3)} | {s_med(j['kms_cores'], 3)} | {grp} | {fl} |")
        else:
            r = j["ratio_ops"]
            d = j["lat_delta_ms"]
            rows.append(
                f"| {v} | {r['n']} | {base} | {s_ci(r)} ({f(r['min'], 3)} to {f(r['max'], 3)}) | "
                f"{s_med(la['p50'])} ({s_med(d['p50'])}) | {s_med(la['p99'])} ({s_med(d['p99'])}) | "
                f"{s_med(la['p999'])} ({s_med(d['p999'])}) | {s_med(j['cpu_ms_per_op'], 3)} "
                f"({s_med(j['cpu_ratio'], 3)}) | {s_med(j['kms_cores'], 3)} | {grp} | {fl} |")
    return rows


def cost_split(data: dict[str, dict[str, Any]], js: Json, rng: random.Random) -> list[str]:
    """Fit delta = fixed + per_MiB * size over the sizes of one (workload, concurrency).

    The fixed part is what an object costs regardless of its size (the key server round trip and
    the data key work); the slope is what the cipher costs per MiB. Needs at least three sizes.
    """
    groups: dict[tuple[str, str, int], dict[str, str]] = {}
    for cid in data:
        kind, wl, size, conc = parse_cid(cid)
        if kind == "warp":
            groups.setdefault((wl, "", conc), {})[size] = cid
    out: list[str] = []
    rows: list[str] = []
    for (wl, _x, conc), by_size in sorted(groups.items()):
        if len(by_size) < 3:
            continue
        ref = data[next(iter(by_size.values()))]["ref"]
        variants = [v for v in data[next(iter(by_size.values()))]["variants"] if v != ref]
        for v in variants:
            xs: list[float] = []
            lat: list[float] = []
            cpu: list[float] = []
            for size, cid in sorted(by_size.items(), key=lambda kv: size_mib(kv[0])):
                blocks = data[cid]["blocks"]
                dl = pair_values(blocks, ref, v, "p50", "diff")
                dc = pair_values(blocks, ref, v, "cpu_ms_per_op", "diff")
                if dl and dc:
                    xs.append(size_mib(size))
                    lat.append(statistics.median(dl))
                    cpu.append(statistics.median(dc))
            if len(xs) < 3:
                continue
            a_l, b_l = lin_fit(xs, lat)
            a_c, b_c = lin_fit(xs, cpu)
            js.setdefault("cost_split", {})[f"{wl}_c{conc}_{v}"] = {
                "latency_fixed_ms": a_l, "latency_per_mib_ms": b_l,
                "cpu_fixed_ms": a_c, "cpu_per_mib_ms": b_c, "sizes_mib": xs}
            rows.append(f"| {wl} | {conc} | {v} | {f(a_l, 3)} | {f(b_l, 3)} | {f(a_c, 3)} | {f(b_c * 1024 / 1000, 3)} |")
    if rows:
        out.append("## Fixed cost per object and cost per byte\n")
        out.append("Least squares fit of the paired difference (variant minus reference, median over pairs) "
                   "against object size, over the sizes of the cell group. `fixed` is the intercept, the cost an "
                   "object pays whatever its size (key server round trip and data key handling). `per GiB` is the "
                   "slope, the cost that grows with the bytes (the cipher). Three points per fit, so read it as an "
                   "estimate, not a measurement with an interval.\n")
        out.append("| workload | concurrency | variant | fixed latency ms per op (p50 delta) | slope latency ms per MiB | "
                   "fixed server cpu ms per op | server cpu core-s per GiB |")
        out.append("|---|---|---|---|---|---|---|")
        out.extend(rows)
        out.append("")
    _ = rng
    return out


def report(run_dir: str) -> int:
    rng = random.Random(7)
    data = collect(run_dir)
    run = sm.read_env(os.path.join(run_dir, "run.txt"))
    lines: list[str] = []
    js: Json = {"run": run, "cells": {}}
    lines.append(f"# Paired results: suite {run.get('suite', '?')} on {run.get('host_label', '?')}\n")
    lines.append("Every ratio is variant over reference inside one block (same repetition, run back to back, "
                 "shuffled order). Values are the median over blocks; the interval is a 95 percent bootstrap "
                 "interval of that median, and the range is min to max. Latency deltas are variant minus "
                 "reference, as medians of the per-pair differences.\n")
    for k in ("duration_s", "warmup_s", "reps", "seed", "server_ncpu", "client_ncpu", "kms_ncpu",
              "load_at_start", "load_at_end", "max_retry", "contention_cores"):
        if k in run:
            lines.append(f"- {k}: {run[k]}")
    lines.append("")
    for cid in sorted(data):
        ent = data[cid]
        kind, wl, size, conc = parse_cid(cid)
        ref: str = ent["ref"]
        blocks: list[dict[str, Json]] = ent["blocks"]
        variants = [v for v in ent["variants"] if any(v in b for b in blocks)]
        if not variants:
            variants = sorted({v for b in blocks for v in b})
        retried = sum(1 for a in ent["attempts"] if a > 0)
        kept = sum(1 for s in ent["status"] if s.startswith("kept"))
        vj = {v: variant_json(blocks, ref, v, rng) for v in variants}
        js["cells"][cid] = {"ref": ref, "blocks": len(blocks), "retried": retried, "kept_contended": kept,
                            "variants": vj}
        lines.append(f"## {kind} {wl} {size} concurrency {conc}\n")
        lines.append(f"Blocks: {len(blocks)}. Repeated after contention: {retried}. Kept after retries: {kept}. "
                     f"Reference: {ref}.\n")
        lines.extend(cell_table(ref, variants, vj))
        lines.append("")
        if any("extras" in vj[v] for v in variants):
            lines.append("| variant | handshake p50 ms | handshake p99 ms | handshake p99.9 ms | bytes client to server | "
                         "bytes server to client |")
            lines.append("|---|---|---|---|---|---|")
            for v in variants:
                ex = vj[v].get("extras", {})
                lines.append(f"| {v} | {s_med(ex.get('hs_p50_ms', {}))} | {s_med(ex.get('hs_p99_ms', {}))} | "
                             f"{s_med(ex.get('hs_p999_ms', {}))} | {s_med(ex.get('hs_bytes_client_to_server', {}), 0)} | "
                             f"{s_med(ex.get('hs_bytes_server_to_client', {}), 0)} |")
            lines.append("")
    lines.extend(cost_split(data, js, rng))
    with open(os.path.join(run_dir, "PAIRED.md"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    with open(os.path.join(run_dir, "paired.json"), "w", encoding="utf-8") as fh:
        json.dump(js, fh, indent=1, sort_keys=True, default=str)
        fh.write("\n")
    return 0


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    cmd = sys.argv[1]
    if cmd == "conncell":
        return conncell(sys.argv[2])
    if cmd == "blockcheck" and len(sys.argv) == 4:
        return blockcheck(sys.argv[2], float(sys.argv[3]))
    if cmd == "report":
        return report(sys.argv[2])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
