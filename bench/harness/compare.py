"""Compare two runs of the same matrix, case by case.

Usage: compare.py RUN_A RUN_B [LABEL_A LABEL_B] [--servers] > comparison.md

With --servers the output is two tables meant for comparing two different servers (B/A is then
read as "B relative to A"): one with throughput, the ratio, its interval and the verdict, one
with latency, server CPU cost, server peak memory and the flags of both sides.

Both runs must come from the same host label. The ratio B/A is shown for throughput with a
rough interval built from the two 95 percent intervals (low/high, high/low), which is wide on
purpose. A case is only called different when the intervals do not overlap and neither side is
flagged noisy, contended or invalid.
"""

import json
import sys
from typing import Any


def load(path: str) -> dict[str, Any]:
    with open(f"{path}/results.json", encoding="utf-8") as fh:
        return json.load(fh)


def key(c: dict[str, Any]) -> tuple[str, str, int]:
    return (c["workload"], c["size"], c["concurrency"])


BAD_FLAGS = {"noisy_cov_over_5pct", "contended", "INVALID_reps_with_errors", "heavy_host_load",
             "client_cpu_over_70"}
SHORT = {"noisy_cov_over_5pct": "noisy", "INVALID_reps_with_errors": "invalid",
         "heavy_host_load": "heavy-load", "client_cpu_over_70": "client-cpu"}


def num(c: dict[str, Any], name: str, digits: int = 2) -> str:
    v = c.get(name, {}).get("median")
    return "-" if v is None else f"{v:,.{digits}f}"


def flag_text(c: dict[str, Any]) -> str:
    return ",".join(SHORT.get(f, f) for f in c["flags"]) or "-"


def servers(a: dict[str, Any], b: dict[str, Any], la: str, lb: str) -> None:
    """Throughput table and cost table for two servers. Ratio is B over A."""
    ia = {key(c): c for c in a["cases"]}
    ib = {key(c): c for c in b["cases"]}
    keys = [k for k in ia if k in ib and ia[k]["ops_per_s"].get("n") and ib[k]["ops_per_s"].get("n")]
    print(f"| workload | size | conc | {la} ops/s | {lb} ops/s | {lb}/{la} | interval | verdict |")
    print("|---|---|---|---|---|---|---|---|")
    for k in keys:
        xo, yo = ia[k]["ops_per_s"], ib[k]["ops_per_s"]
        ratio = yo["median"] / xo["median"]
        lo = yo["min"] / xo["max"] if xo["max"] else float("nan")
        hi = yo["max"] / xo["min"] if xo["min"] else float("nan")
        shaky = bool(BAD_FLAGS & set(ia[k]["flags"]) or BAD_FLAGS & set(ib[k]["flags"]))
        if lo > 1:
            verdict = f"{lb} higher"
        elif hi < 1:
            verdict = f"{la} higher"
        else:
            verdict = "inside noise"
        if shaky:
            verdict += " (flagged)"
        print(f"| {k[0]} | {k[1]} | {k[2]} | {xo['median']:,.0f} | {yo['median']:,.0f} | {ratio:.2f} "
              f"| {lo:.2f} to {hi:.2f} | {verdict} |")
    print()
    print(f"| workload | size | conc | p50 ms {la} | p50 ms {lb} | p99 ms {la} | p99 ms {lb} "
          f"| core-s/GiB {la} | core-s/GiB {lb} | peak RSS MiB {la} | peak RSS MiB {lb} "
          f"| flags {la} | flags {lb} |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    for k in keys:
        x, y = ia[k], ib[k]
        print(f"| {k[0]} | {k[1]} | {k[2]} | {num(x, 'lat_p50_ms')} | {num(y, 'lat_p50_ms')} "
              f"| {num(x, 'lat_p99_ms')} | {num(y, 'lat_p99_ms')} "
              f"| {num(x, 'server_core_s_per_gib')} | {num(y, 'server_core_s_per_gib')} "
              f"| {num(x, 'server_rss_peak_mib', 0)} | {num(y, 'server_rss_peak_mib', 0)} "
              f"| {flag_text(x)} | {flag_text(y)} |")


def main() -> int:
    args = [x for x in sys.argv[1:] if x != "--servers"]
    if len(args) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    la = args[2] if len(args) > 2 else "A"
    lb = args[3] if len(args) > 3 else "B"
    if "--servers" in sys.argv:
        servers(load(args[0]), load(args[1]), la, lb)
        return 0
    a, b = load(args[0]), load(args[1])
    ia = {key(c): c for c in a["cases"]}
    ib = {key(c): c for c in b["cases"]}
    print(f"| workload | size | conc | {la} ops/s | {lb} ops/s | {lb}/{la} | rough range "
          f"| {la} p99 ms | {lb} p99 ms | {la} core-s/GiB | {lb} core-s/GiB | verdict |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|")
    for k in sorted(ia):
        if k not in ib:
            continue
        x, y = ia[k], ib[k]
        xo, yo = x["ops_per_s"], y["ops_per_s"]
        if not xo.get("n") or not yo.get("n"):
            continue
        ratio = yo["median"] / xo["median"]
        lo = yo["ci_lo"] / xo["ci_hi"] if xo["ci_hi"] else float("nan")
        hi = yo["ci_hi"] / xo["ci_lo"] if xo["ci_lo"] else float("nan")
        bad = {"noisy_cov_over_5pct", "contended", "INVALID_reps_with_errors", "heavy_host_load",
               "client_cpu_over_70"}
        shaky = bool(bad & set(x["flags"]) or bad & set(y["flags"]))
        if yo["ci_lo"] > xo["ci_hi"] or yo["ci_hi"] < xo["ci_lo"]:
            verdict = "intervals apart" + (" (but flagged)" if shaky else "")
        else:
            verdict = "overlap, no difference shown"

        def f(c: dict[str, Any], name: str) -> str:
            v = c[name].get("median")
            return "-" if v is None else f"{v:,.2f}"

        print(f"| {k[0]} | {k[1]} | {k[2]} | {xo['median']:,.0f} | {yo['median']:,.0f} | {ratio:.2f} "
              f"| {lo:.2f} to {hi:.2f} | {f(x, 'lat_p99_ms')} | {f(y, 'lat_p99_ms')} "
              f"| {f(x, 'server_core_s_per_gib')} | {f(y, 'server_core_s_per_gib')} | {verdict} |")
    return 0


if __name__ == "__main__":
    sys.exit(main())
