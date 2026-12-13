"""Summarize the results.jsonl files of the power-loss cycles as a Markdown table.

  report.py DIR...      each DIR holds a results.jsonl written by cycles.sh (one label per directory)
"""
from __future__ import annotations

import json
import statistics
import sys
from pathlib import Path


def row(d: Path) -> str:
    rows = [json.loads(x) for x in (d / "results.jsonl").read_text(encoding="utf-8").splitlines() if x.strip()]
    v = [r.get("verify", {}) for r in rows]

    def total(k: str) -> int:
        return sum(int(x.get(k, 0)) for x in v)

    def last(k: str) -> int:  # the extras are counted over the whole listing every cycle, so the last cycle is the total
        return int(v[-1].get(k, 0))

    rec = [float(r["recovery_to_ready_s"]) for r in rows if float(r["recovery_to_ready_s"]) >= 0]
    modes = sorted({"strict" if "mode:strict" in r.get("durability_line", "") else (r.get("durability_line", "") or "none seen")[-60:] for r in rows})
    ns = sum(int(r.get("nonstrict_lines", 0)) for r in rows)
    bad_cycles = sum(1 for r in rows if int(r.get("verify_rc", 1)) != 0)
    mb = sum(int(r["acked_bytes"]) for r in rows) / 1048576
    rec_s = f"{statistics.median(rec):.0f} / {max(rec):.0f}" if rec else "n/a"
    return (
        f"| {rows[0]['label']} | {rows[0]['kind']} | {len(rows)} | {total('acknowledged')} | {mb:.0f} | {total('verified')} | {total('missing')} | "
        f"{total('corrupt')} | {max(int(x.get('partial', 0)) for x in v)} | {total('earlier_gone_or_resized')} | {last('extra_complete')} | {bad_cycles} | {rec_s} | {ns} | {'; '.join(modes)} |"
    )


def main() -> int:
    print("| label | cut | cycles | acknowledged | MiB | verified | missing | corrupt | partial | earlier gone | extra complete | failed cycles | ready s (median / max) | non-strict log lines | mode line |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    for a in sys.argv[1:]:
        print(row(Path(a)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
