#!/usr/bin/env bash
# Test 3 repeated: each lag workload RUNS times (default 5), with the one-minute
# load average of both servers recorded before every run. Requires t1_setup.sh a2b.
#   RUNS=5 t3r_lag_repeat.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

runs=${RUNS:-5}
out="$RESULTS_LOCAL/t3r.jsonl"
: >"$out"

load() { remote "$1" cut -d' ' -f1 /proc/loadavg; }

run_one() { # NAME RUN args...
  local name=$1 i=$2 la lb res
  shift 2
  la=$(load "$HOST_A")
  lb=$(load "$HOST_B")
  res=$(ra python3 scripts/s3tool.py lag --bucket "$BUCKET" --prefix "t3r/$name/$i/" "$@")
  echo "$res" | python3 -c '
import json, sys
d = json.load(sys.stdin)
d.update(name=sys.argv[1], run=int(sys.argv[2]), load_a=float(sys.argv[3]), load_b=float(sys.argv[4]))
print(json.dumps(d))' "$name" "$i" "$la" "$lb" | tee -a "$out" | python3 -c '
import json, sys
d = json.load(sys.stdin); l = d["lag_seconds"]
print("%s run %d: p50 %.3f p95 %.3f max %.3f drain %.3f load A %.1f B %.1f" % (d["name"], d["run"], l["p50"], l["p95"], l["max"], d.get("drain_after_last_ack_s", float("nan")), d["load_a"], d["load_b"]))'
}

for i in $(seq 1 "$runs"); do
  run_one small-1KB "$i" --mode paced --n 50 --size 1024 --interval 0.5 --poll 0.02
  run_one 10MB "$i" --mode paced --n 10 --size 10485760 --interval 2 --poll 0.05
  run_one 100MB "$i" --mode paced --n 4 --size 104857600 --interval 4 --poll 0.1 --timeout 600
  run_one burst-2000x1KB "$i" --mode burst --n 2000 --size 1024 --workers 16 --poll 0.05 --timeout 900
  run_one burst-300x1MB "$i" --mode burst --n 300 --size 1048576 --workers 8 --poll 0.1 --timeout 900
done

python3 - "$out" <<'PY'
import collections, json, statistics, sys
by = collections.defaultdict(list)
for l in open(sys.argv[1]):
    d = json.loads(l)
    by[d["name"]].append(d)
print("\nper workload, over runs: median of the per-run p50 / p95 / max lag (seconds), min-max of the per-run p50")
for n, ds in by.items():
    p50 = [d["lag_seconds"]["p50"] for d in ds]
    p95 = [d["lag_seconds"]["p95"] for d in ds]
    mx = [d["lag_seconds"]["max"] for d in ds]
    print("%-18s runs %d  p50 %.3f (%.3f-%.3f)  p95 %.3f  max %.3f (worst %.3f)  load B %.0f-%.0f"
          % (n, len(ds), statistics.median(p50), min(p50), max(p50), statistics.median(p95), statistics.median(mx), max(mx),
             min(d["load_b"] for d in ds), max(d["load_b"] for d in ds)))
PY
