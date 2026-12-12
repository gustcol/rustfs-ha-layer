"""Compare two runs of the same matrix, case by case.

Usage: compare.py RUN_A RUN_B [LABEL_A LABEL_B] > comparison.md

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


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    la = sys.argv[3] if len(sys.argv) > 3 else "A"
    lb = sys.argv[4] if len(sys.argv) > 4 else "B"
    a, b = load(sys.argv[1]), load(sys.argv[2])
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
