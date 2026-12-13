"""Turn raw benchmark output into per-cell JSON and a run summary.

Usage:
    summarize.py cell DIR   summarize one cell (called by run.sh after each cell)
    summarize.py run DIR    aggregate all cells of a run into results.json, results.csv, SUMMARY.md
"""

import csv
import datetime
import json
import math
import os
import random
import statistics
import sys
from typing import Any

CLIENT_CPU_LIMIT = 0.70
NOISY_COV = 0.05
HEAVY_LOAD_FRACTION = 0.75
PCTS = [("p50", 50.0), ("p90", 90.0), ("p99", 99.0), ("p999", 99.9)]


def read_env(path: str) -> dict[str, str]:
    """Read key=value lines. Files written by older versions used the .env suffix."""
    out: dict[str, str] = {}
    if not os.path.exists(path) and path.endswith(".txt"):
        path = path[:-4] + ".env"
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                if "=" in line:
                    k, v = line.rstrip("\n").split("=", 1)
                    out[k] = v
    except OSError:
        pass
    return out


def parse_ts(text: str) -> float:
    """Parse an RFC 3339 timestamp with up to nanosecond digits into epoch seconds."""
    t = text.strip()
    if t.endswith("Z"):
        t = t[:-1] + "+00:00"
    if "." in t:
        head, rest = t.split(".", 1)
        digits = ""
        for i, ch in enumerate(rest):
            if not ch.isdigit():
                tail = rest[i:]
                break
            digits += ch
        else:
            tail = ""
        t = f"{head}.{digits[:6].ljust(6, '0')}{tail}"
    return datetime.datetime.fromisoformat(t).timestamp()


def percentile(sorted_vals: list[float], pct: float) -> float:
    """Nearest-rank percentile of an already sorted list."""
    if not sorted_vals:
        return float("nan")
    rank = max(1, math.ceil(pct / 100.0 * len(sorted_vals)))
    return sorted_vals[min(rank, len(sorted_vals)) - 1]


def read_samples(path: str) -> list[list[float]]:
    rows: list[list[float]] = []
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) == 11:
                    rows.append([float(p) for p in parts])
    except (OSError, ValueError):
        pass
    return rows


def resource_stats(
    samples: list[list[float]], t0: float, t1: float, meta: dict[str, str], whole: bool
) -> dict[str, Any]:
    """CPU and memory over the window [t0, t1] (the whole sample span when `whole`)."""
    if len(samples) < 2:
        return {}
    if whole and samples:
        t0, t1 = samples[0][0], samples[-1][0]
    # Drop samples taken before the load generator's cgroup existed or after it was removed.
    samples = [s for s in samples if s[1] > 0 and s[4] > 0]
    if len(samples) < 2:
        return {}
    inside = [s for s in samples if t0 <= s[0] <= t1]
    if len(inside) < 2:
        inside = samples
    a, b = inside[0], inside[-1]
    wall = max(b[0] - a[0], 1e-9)
    srv_cpu_s = (b[1] - a[1]) / 1e6
    cli_cpu_s = (b[4] - a[4]) / 1e6
    n_srv = float(meta.get("server_ncpu", "1"))
    n_cli = float(meta.get("client_ncpu", "1"))
    d_sb, d_st = b[6] - a[6], b[7] - a[7]
    d_cb, d_ct = b[8] - a[8], b[9] - a[9]
    srv_set_busy = d_sb / d_st if d_st > 0 else 0.0
    cli_set_busy = d_cb / d_ct if d_ct > 0 else 0.0
    return {
        "window_s": wall,
        "server_cpu_core_s": srv_cpu_s,
        "server_cpu_cores_avg": srv_cpu_s / wall,
        "client_cpu_core_s": cli_cpu_s,
        "client_cpu_util": cli_cpu_s / wall / n_cli,
        "server_rss_peak_mib": max(s[3] for s in inside) / 2**20,
        "server_mem_peak_mib": max(s[2] for s in inside) / 2**20,
        "other_tenants_busy_server_cores": max(0.0, srv_set_busy - srv_cpu_s / wall / n_srv),
        "other_tenants_busy_client_cores": max(0.0, cli_set_busy - cli_cpu_s / wall / n_cli),
        "load1_max": max(s[10] for s in samples),
    }


# Operations that make up each workload, and the one that marks the start of the timed phase.
# Warp stores its preparation uploads in the same file, so they have to be filtered out.
WORKLOAD_OPS: dict[str, tuple[set[str], str]] = {
    "put": ({"PUT"}, "PUT"),
    "mpart": ({"PUTPART"}, "PUTPART"),
    "get": ({"GET"}, "GET"),
    "range": ({"GET"}, "GET"),
    "mixed": ({"GET", "PUT"}, "GET"),
    "list": ({"LIST"}, "LIST"),
}


def summarize_warp(cell_dir: str, meta: dict[str, str]) -> dict[str, Any]:
    path = os.path.join(cell_dir, "raw.tsv")
    duration = float(meta["duration_s"])
    warmup = float(meta["warmup_s"])
    wanted, marker = WORKLOAD_OPS[meta["workload"]]
    with open(path, encoding="utf-8") as fh:
        reader = csv.DictReader((ln for ln in fh if not ln.startswith("#")), delimiter="\t")
        rows = [r for r in reader if r.get("op") in wanted]
    marker_starts = [parse_ts(r["start"]) for r in rows if r["op"] == marker]
    if not marker_starts:
        return {"error": "no timed operations in raw data"}
    t_first = min(marker_starts)
    m0 = t_first + warmup
    m1 = m0 + duration
    lat: list[float] = []
    total_bytes = 0
    ops = 0
    errors_all = 0
    errors_window = 0
    per_op: dict[str, int] = {}
    for r in rows:
        if parse_ts(r["start"]) < t_first:
            continue  # preparation upload of a mixed or list run
        err = (r.get("error") or "").strip()
        if err:
            errors_all += 1
        end = parse_ts(r["end"])
        if not (m0 <= end <= m1):
            continue
        if err:
            errors_window += 1
            continue
        ops += 1
        per_op[r["op"]] = per_op.get(r["op"], 0) + 1
        total_bytes += int(r["bytes"])
        lat.append(float(r["duration_ns"]) / 1e6)
    lat.sort()
    window = duration
    out: dict[str, Any] = {
        "tool": "warp",
        "ops": ops,
        "ops_per_s": ops / window,
        "mib_per_s": total_bytes / 2**20 / window,
        "bytes": total_bytes,
        "errors_total": errors_all,
        "errors_in_window": errors_window,
        "ops_by_type": per_op,
        "window": [m0, m1],
    }
    for name, p in PCTS:
        out[f"lat_{name}_ms"] = percentile(lat, p)
    return out


def summarize_oha(cell_dir: str) -> dict[str, Any]:
    with open(os.path.join(cell_dir, "oha.json"), encoding="utf-8") as fh:
        d = json.load(fh)
    s = d["summary"]
    pc = d.get("latencyPercentiles", {})
    status = d.get("statusCodeDistribution", {})
    bad = sum(v for k, v in status.items() if not k.startswith("2"))
    err_dist = d.get("errorDistribution", {})
    # oha cancels the requests still in flight when -z expires (unless -w is given) and lists them
    # as "aborted due to deadline". They are not server errors, so they are counted separately.
    aborted = sum(v for k, v in err_dist.items() if "deadline" in k)
    errors = bad + sum(err_dist.values()) - aborted
    out: dict[str, Any] = {
        "tool": "oha",
        # summary.total is the run time in seconds, not a request count
        "ops": sum(v for k, v in status.items() if k.startswith("2")),
        "aborted_at_deadline": aborted,
        "ops_per_s": s["requestsPerSec"],
        "mib_per_s": s["sizePerSec"] / 2**20,
        "bytes": s.get("totalData", 0),
        "errors_total": errors,
        "errors_in_window": errors,
        "note": "oha has no warmup phase; the whole run is measured",
    }
    for name, key in (("p50", "p50"), ("p90", "p90"), ("p99", "p99"), ("p999", "p99.9")):
        out[f"lat_{name}_ms"] = float(pc.get(key, float("nan"))) * 1000.0
    return out


def _loads(meta: dict[str, str]) -> list[float]:
    """Load average (1 min) before and after a cell."""
    out: list[float] = []
    for key in ("pre_load", "post_load"):
        try:
            out.append(float(meta.get(key, "0").split()[0]))
        except (ValueError, IndexError):
            out.append(0.0)
    return out


def summarize_cell(cell_dir: str) -> int:
    meta = read_env(os.path.join(cell_dir, "meta.txt"))
    result: dict[str, Any]
    if meta.get("workload") == "http1":
        result = summarize_oha(cell_dir)
    else:
        result = summarize_warp(cell_dir, meta)
    samples = read_samples(os.path.join(cell_dir, "samples.txt"))
    window = result.get("window")
    whole = window is None
    t0, t1 = (window[0], window[1]) if window else (0.0, 0.0)
    res = resource_stats(samples, t0, t1, meta, whole)
    result["resources"] = res
    if window:
        result["window_epoch"] = list(window)
    result.pop("window", None)
    # Cores in use divided by GiB per second moved gives core-seconds per GiB. Both are rates, so
    # the answer does not depend on the sampler boundaries matching the measured window.
    gib_per_s = result.get("bytes", 0) / 2**30 / float(meta["duration_s"])
    if res and gib_per_s > 0:
        result["server_core_s_per_gib"] = res["server_cpu_cores_avg"] / gib_per_s
    flags: list[str] = []
    if "error" in result:
        flags.extend(["errors", "no_data"])
    if result.get("errors_total", 0) or meta.get("client_exit", "0") != "0":
        flags.append("errors")
    if res and res.get("client_cpu_util", 0) > CLIENT_CPU_LIMIT:
        flags.append("client_cpu_over_70")
    if meta.get("contended") == "1":
        flags.append("contended")
    if int(meta.get("server_error_lines", "0") or 0) > 0:
        flags.append("server_log_errors")
    result["flags"] = flags
    result["meta"] = meta
    with open(os.path.join(cell_dir, "cell.json"), "w", encoding="utf-8") as fh:
        json.dump(result, fh, indent=1, sort_keys=True, default=str)
        fh.write("\n")
    return 0


# ---------------------------------------------------------------- run level

def boot_ci(vals: list[float], rng: random.Random, n: int = 5000) -> tuple[float, float]:
    """95 percent bootstrap interval of the median. With fewer than 5 values it is the range."""
    if len(vals) < 5:
        return (min(vals), max(vals))
    meds = sorted(
        statistics.median(rng.choices(vals, k=len(vals))) for _ in range(n)
    )
    return (meds[int(0.025 * n)], meds[int(0.975 * n) - 1])


def stat(vals: list[float], rng: random.Random) -> dict[str, Any]:
    vals = [v for v in vals if not math.isnan(v)]
    if not vals:
        return {"n": 0}
    med = statistics.median(vals)
    lo, hi = boot_ci(vals, rng)
    mean = statistics.fmean(vals)
    cov = statistics.stdev(vals) / mean if len(vals) > 1 and mean else 0.0
    return {"n": len(vals), "median": med, "ci_lo": lo, "ci_hi": hi, "cov": cov,
            "min": min(vals), "max": max(vals)}


def load_cells(run_dir: str) -> list[dict[str, Any]]:
    cells: list[dict[str, Any]] = []
    root = os.path.join(run_dir, "cells")
    for name in sorted(os.listdir(root)):
        p = os.path.join(root, name, "cell.json")
        if os.path.exists(p):
            with open(p, encoding="utf-8") as fh:
                cells.append(json.load(fh))
    return cells


def fmt(x: float | None, digits: int = 1) -> str:
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return "-"
    return f"{x:,.{digits}f}"


def summarize_run(run_dir: str) -> int:
    rng = random.Random(1)
    cells = load_cells(run_dir)
    run_env0 = read_env(os.path.join(run_dir, "run.txt"))
    heavy = HEAVY_LOAD_FRACTION * float(run_env0.get("host_cpus", "128"))
    ordered = sorted(cells, key=lambda c: float(c["meta"].get("pre_epoch", "0") or 0))
    host_load = {}
    if ordered:
        allv = [v for c in cells for v in _loads(c["meta"])]
        host_load = {
            "load1_at_first_cell_start": _loads(ordered[0]["meta"])[0],
            "load1_at_last_cell_end": _loads(ordered[-1]["meta"])[1],
            "load1_min": min(allv), "load1_max": max(allv),
            "heavy_threshold": heavy,
            "cells_over_threshold": sum(1 for c in cells if max(_loads(c["meta"])) > heavy),
            "cells_total": len(cells),
        }
    groups: dict[tuple[str, int, int, str], list[dict[str, Any]]] = {}
    for c in cells:
        m = c["meta"]
        key = (m["workload"], int(m["concurrency"]), int(m["size_bytes"]), m["size"])
        groups.setdefault(key, []).append(c)
    agg: list[dict[str, Any]] = []
    for key in sorted(groups):
        reps = groups[key]
        good = [r for r in reps if "errors" not in r["flags"] and "ops_per_s" in r]
        bad = len(reps) - len(good)
        entry: dict[str, Any] = {
            "workload": key[0], "concurrency": key[1], "size": key[3],
            "reps_run": len(reps), "reps_with_errors": bad,
            "errors_total": sum(int(r.get("errors_total", 0)) for r in reps),
            "ops_per_s": stat([r["ops_per_s"] for r in good], rng),
            "mib_per_s": stat([r["mib_per_s"] for r in good], rng),
        }
        for name, _ in PCTS:
            entry[f"lat_{name}_ms"] = stat([r[f"lat_{name}_ms"] for r in good], rng)
        res = [r["resources"] for r in good if r.get("resources")]
        entry["server_cpu_cores"] = stat([x["server_cpu_cores_avg"] for x in res], rng)
        entry["server_core_s_per_gib"] = stat(
            [r["server_core_s_per_gib"] for r in good if "server_core_s_per_gib" in r], rng)
        entry["server_rss_peak_mib"] = stat([x["server_rss_peak_mib"] for x in res], rng)
        entry["client_cpu_util_max"] = max((x["client_cpu_util"] for x in res), default=0.0)
        entry["other_tenants_busy_cores_max"] = max(
            (x["other_tenants_busy_server_cores"] + x["other_tenants_busy_client_cores"] for x in res),
            default=0.0)
        flags: set[str] = set()
        for r in reps:
            flags.update(r["flags"])
            if max(_loads(r["meta"])) > heavy:
                flags.add("heavy_host_load")
        thr = entry["mib_per_s"] if key[0] in ("put", "get", "mpart", "range") and key[2] >= 1048576 else entry["ops_per_s"]
        if thr.get("n", 0) > 1 and thr.get("cov", 0) > NOISY_COV:
            flags.add("noisy_cov_over_5pct")
        if bad:
            flags.add("INVALID_reps_with_errors")
        entry["flags"] = sorted(flags)
        agg.append(entry)

    # Does doubling concurrency still raise throughput? Compare the two highest levels per case.
    plateau: list[dict[str, Any]] = []
    by_case: dict[tuple[str, str], dict[int, dict[str, Any]]] = {}
    for e in agg:
        by_case.setdefault((e["workload"], e["size"]), {})[e["concurrency"]] = e
    for (wl, size), levels in sorted(by_case.items()):
        cs = sorted(levels)
        if len(cs) < 2:
            continue
        lo, hi = levels[cs[-2]], levels[cs[-1]]
        a, b = lo["ops_per_s"].get("median"), hi["ops_per_s"].get("median")
        if a and b:
            plateau.append({"workload": wl, "size": size, "from_c": cs[-2], "to_c": cs[-1],
                            "gain_pct": 100 * (b / a - 1)})

    run_env = read_env(os.path.join(run_dir, "run.txt"))
    out = {"run": run_env, "host_load": host_load, "cases": agg, "concurrency_scaling": plateau,
           "reps": [{"cell": c["meta"].get("workload"), "size": c["meta"].get("size"),
                     "concurrency": c["meta"].get("concurrency"), "rep": c["meta"].get("rep"),
                     "ops_per_s": c.get("ops_per_s"), "mib_per_s": c.get("mib_per_s"),
                     "errors": c.get("errors_total"), "flags": c.get("flags"),
                     "pre_load": c["meta"].get("pre_load"), "post_load": c["meta"].get("post_load"),
                     "pre_busy_server_pct": c["meta"].get("pre_busy_server_pct"),
                     "waited_s": c["meta"].get("waited_s")} for c in cells]}
    with open(os.path.join(run_dir, "results.json"), "w", encoding="utf-8") as fh:
        json.dump(out, fh, indent=1, sort_keys=True, default=str)
        fh.write("\n")
    write_csv(run_dir, agg)
    write_markdown(run_dir, run_env, agg, plateau, host_load)
    return 0


def write_csv(run_dir: str, agg: list[dict[str, Any]]) -> None:
    cols = ["workload", "size", "concurrency", "reps_run", "reps_with_errors", "errors_total",
            "ops_per_s_median", "ops_per_s_ci_lo", "ops_per_s_ci_hi", "mib_per_s_median",
            "mib_per_s_cov", "p50_ms", "p90_ms", "p99_ms", "p999_ms", "server_cores",
            "core_s_per_gib", "rss_peak_mib", "client_cpu_util_max", "flags"]
    with open(os.path.join(run_dir, "results.csv"), "w", encoding="utf-8", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(cols)
        for e in agg:
            w.writerow([
                e["workload"], e["size"], e["concurrency"], e["reps_run"], e["reps_with_errors"],
                e["errors_total"], e["ops_per_s"].get("median"), e["ops_per_s"].get("ci_lo"),
                e["ops_per_s"].get("ci_hi"), e["mib_per_s"].get("median"), e["mib_per_s"].get("cov"),
                e["lat_p50_ms"].get("median"), e["lat_p90_ms"].get("median"),
                e["lat_p99_ms"].get("median"), e["lat_p999_ms"].get("median"),
                e["server_cpu_cores"].get("median"), e["server_core_s_per_gib"].get("median"),
                e["server_rss_peak_mib"].get("median"), e["client_cpu_util_max"], ";".join(e["flags"]),
            ])


def write_markdown(run_dir: str, run_env: dict[str, str], agg: list[dict[str, Any]],
                   plateau: list[dict[str, Any]], host_load: dict[str, Any]) -> None:
    L: list[str] = []
    L.append(f"# Benchmark summary: {run_env.get('image_label', '?')} on {run_env.get('host_label', '?')}")
    L.append("")
    L.append(f"Transport `{run_env.get('transport')}`, SSE `{run_env.get('sse')}`, key backend "
             f"`{run_env.get('key_backend')}`, topology `{run_env.get('topology')}`. "
             f"Profile `{run_env.get('profile')}`: {run_env.get('duration_s')} s measured after "
             f"{run_env.get('warmup_s')} s warmup, {run_env.get('reps')} repetitions per case, "
             f"order shuffled (seed {run_env.get('seed')}). Host facts are in `manifest.json`.")
    L.append("")
    L.append("Each number is the median over repetitions. The bracket is a 95% bootstrap interval of "
             "the median (with fewer than 5 repetitions it is simply min to max). CoV is the "
             "coefficient of variation of throughput across repetitions. A case with any error in "
             "any repetition is marked INVALID and the failing repetitions are left out of the numbers.")
    L.append("")
    if host_load:
        L.append(f"Host load average (1 min) was {host_load['load1_at_first_cell_start']:.0f} when the first "
                 f"cell started and {host_load['load1_at_last_cell_end']:.0f} when the last one ended; "
                 f"range over all cells {host_load['load1_min']:.0f} to {host_load['load1_max']:.0f}. "
                 f"{host_load['cells_over_threshold']} of {host_load['cells_total']} cell runs saw a load "
                 f"above {host_load['heavy_threshold']:.0f} (flag `heavy_host_load`). The host is shared "
                 "with production work, so treat every figure as measured under background load.")
        L.append("")
    L.append("| workload | size | conc | ops/s | MiB/s [95% CI] | CoV | p50 ms | p90 ms | p99 ms | p99.9 ms "
             "| srv cores | core-s/GiB | srv RSS MiB | cli CPU max | errors | flags |")
    L.append("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    for e in agg:
        mib = e["mib_per_s"]
        ci = f"{fmt(mib.get('median'))} [{fmt(mib.get('ci_lo'))}, {fmt(mib.get('ci_hi'))}]" if mib.get("n") else "-"
        L.append(
            f"| {e['workload']} | {e['size']} | {e['concurrency']} | {fmt(e['ops_per_s'].get('median'), 0)} | {ci} "
            f"| {fmt(100 * mib.get('cov', 0.0))}% | {fmt(e['lat_p50_ms'].get('median'), 2)} "
            f"| {fmt(e['lat_p90_ms'].get('median'), 2)} | {fmt(e['lat_p99_ms'].get('median'), 2)} "
            f"| {fmt(e['lat_p999_ms'].get('median'), 2)} | {fmt(e['server_cpu_cores'].get('median'), 2)} "
            f"| {fmt(e['server_core_s_per_gib'].get('median'), 2)} | {fmt(e['server_rss_peak_mib'].get('median'), 0)} "
            f"| {fmt(100 * e['client_cpu_util_max'], 0)}% | {e['errors_total']} | {', '.join(e['flags']) or '-'} |")
    L.append("")
    if plateau:
        L.append("## Does the client limit the result?")
        L.append("")
        L.append("Throughput gain (ops/s) from the second highest to the highest concurrency level. "
                 "A large gain means the server was not yet saturated at the lower level. A gain near "
                 "zero or negative with low client CPU means a server-limited plateau.")
        L.append("")
        L.append("| workload | size | from conc | to conc | ops/s gain |")
        L.append("|---|---|---|---|---|")
        for p in plateau:
            L.append(f"| {p['workload']} | {p['size']} | {p['from_c']} | {p['to_c']} | {fmt(p['gain_pct'])}% |")
        L.append("")
    flagged = [e for e in agg if e["flags"]]
    L.append("## Flags")
    L.append("")
    if flagged:
        for e in flagged:
            L.append(f"- {e['workload']} {e['size']} c={e['concurrency']}: {', '.join(e['flags'])}")
    else:
        L.append("None.")
    L.append("")
    with open(os.path.join(run_dir, "SUMMARY.md"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(L))


def main() -> int:
    if len(sys.argv) != 3 or sys.argv[1] not in ("cell", "run"):
        print(__doc__, file=sys.stderr)
        return 2
    return summarize_cell(sys.argv[2]) if sys.argv[1] == "cell" else summarize_run(sys.argv[2])


if __name__ == "__main__":
    sys.exit(main())
