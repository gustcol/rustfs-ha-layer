#!/usr/bin/env bash
# Test 12: lag versus CPU contention on site B. For each setting, a burst of
# 2000 x 1 KB is written to A and timed until readable on B (RUNS repeats).
#   quota   docker update --cpus N on B's container (its limit is 2 CPUs normally)
#   hog     K busy loops inside B's container, competing with RustFS for its 2 CPUs
# Also counts the slow-path warnings B logged during each run.
# Requires t1_setup.sh a2b. B's container is restored to its normal limit at the end.
#   RUNS=2 t12_contention.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

runs=${RUNS:-2}
out="$RESULTS_LOCAL/t12.jsonl"
: >"$out"
c=rustfsha-twosite-b

warn_count() { rb bash -c "docker exec $c sh -c 'cat /logs/*' 2>/dev/null | grep -cE 'remains in flight|commit tail is slow|still pending' || true"; }
hog_start() { # K
  local k=$1 i
  for i in $(seq 1 "$k"); do
    rb bash -c "docker exec -d $c sh -c 'while :; do :; done'"
  done
}
hog_stop() { rb bash -c "docker exec $c sh -c 'pkill -f \"while :\" || true; true'" >/dev/null 2>&1 || true; }
trap 'hog_stop; rb docker update --cpus 2 '"$c"' >/dev/null || true' EXIT

run_case() { # LABEL
  local label=$1 i w0 w1 res lb
  for i in $(seq 1 "$runs"); do
    lb=$(remote "$HOST_B" cut -d' ' -f1 /proc/loadavg)
    w0=$(warn_count)
    res=$(ra python3 scripts/s3tool.py lag --bucket "$BUCKET" --prefix "t12/$label/$i/" --mode burst --n 2000 --size 1024 \
      --workers 16 --poll 0.05 --timeout 600)
    w1=$(warn_count)
    echo "$res" | python3 -c '
import json, sys
d = json.load(sys.stdin)
d.update(label=sys.argv[1], run=int(sys.argv[2]), load_b=float(sys.argv[3]), slow_warnings=int(sys.argv[4]) - int(sys.argv[5]))
print(json.dumps(d))' "$label" "$i" "$lb" "$w1" "$w0" >>"$out"
    tail -1 "$out" | python3 -c '
import json, sys
d = json.load(sys.stdin); l = d["lag_seconds"]
print("%-12s run %d: p50 %.2f p95 %.2f max %.2f drain %.2f s, B warnings %d, B load %.1f" % (d["label"], d["run"], l["p50"], l["p95"], l["max"], d.get("drain_after_last_ack_s", float("nan")), d["slow_warnings"], d["load_b"]))'
  done
}

run_case baseline-2cpu
for q in 1 0.5 0.25 0.1; do
  rb docker update --cpus "$q" "$c" >/dev/null
  run_case "quota-$q"
done
rb docker update --cpus 2 "$c" >/dev/null
for k in 2 4 8; do
  hog_start "$k"
  run_case "hog-$k"
  hog_stop
done
