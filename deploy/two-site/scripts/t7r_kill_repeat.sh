#!/usr/bin/env bash
# Test 7 repeated: kill site A hard during a write loop RUNS times (default 5).
# Per run: acknowledged writes missing on B, and how long before the kill each
# missing write was acknowledged, plus the host load. A is restarted and its
# tail drained to B between runs. Requires t1_setup.sh a2b.
#   RUNS=5 t7r_kill_repeat.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

runs=${RUNS:-5}
run_s=${RUN_SECONDS:-15}
cap=${DRAIN_CAP:-900}
out="$RESULTS_LOCAL/t7r.jsonl"
: >"$out"

for i in $(seq 1 "$runs"); do
  m="manifests/t7r-$i.csv"
  ra rm -f "$m"
  la=$(remote "$HOST_A" cut -d' ' -f1 /proc/loadavg)
  lb=$(remote "$HOST_B" cut -d' ' -f1 /proc/loadavg)
  s3 a writeloop --bucket "$BUCKET" --prefix "t7r/$i/" --manifest "$m" --size 1024 --duration 120 --interval 0 \
    --timeout 5 --max-fail 3 >"$RESULTS_LOCAL/t7r-$i-loop.json" &
  wl=$!
  sleep "$run_s"
  t_kill=$(ra bash -c 'date +%s.%N; docker kill rustfsha-twosite-a >/dev/null' | head -1)
  wait "$wl" || true
  sleep 15
  s3 a verify --bucket "$BUCKET" --site b --manifest "$m" --head-only --report "manifests/t7r-$i-rpo.json" >/dev/null || true
  ra python3 - "$m" "manifests/t7r-$i-rpo.json" "$t_kill" "$i" "$la" "$lb" >>"$out" <<'PY'
import csv, json, sys
m, rpo, t_kill, run, la, lb = sys.argv[1:7]
t_kill = float(t_kill)
acks = {r["key"]: float(r["t_ack_epoch"]) for r in csv.DictReader(open(m)) if r["op"] == "put"}
miss = json.load(open(rpo))["missing"]
ages = sorted(round(t_kill - acks[x["key"]], 3) for x in miss)
last_ack = max(acks.values())
print(json.dumps({"run": int(run), "acked": len(acks), "missing_on_b": len(miss), "age_before_kill_s": ages,
                  "last_ack_before_kill_s": round(t_kill - last_ack, 3), "load_a": float(la), "load_b": float(lb)}))
PY
  tail -1 "$out" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("run %d: acked %d, missing %d, ages %s, load A %.1f B %.1f" % (d["run"], d["acked"], d["missing_on_b"], d["age_before_kill_s"], d["load_a"], d["load_b"]))'
  site_ctl a start >/dev/null
  t0=$SECONDS
  while [ $((SECONDS - t0)) -lt "$cap" ]; do
    out_v=$(s3 a verify --bucket "$BUCKET" --site b --manifest "$m" --head-only || true)
    [ "$(echo "$out_v" | json_get missing)" = 0 ] && break
    sleep 5
  done
  echo "run $i: tail drained $((SECONDS - t0)) s after A became healthy"
done

python3 - "$out" <<'PY'
import json, statistics, sys
ds = [json.loads(l) for l in open(sys.argv[1])]
miss = [d["missing_on_b"] for d in ds]
ages = sorted(a for d in ds for a in d["age_before_kill_s"])
print("\nruns %d: missing per run %s (median %s, max %d)" % (len(ds), miss, statistics.median(miss), max(miss)))
if ages:
    print("age of missing writes before the kill: min %.2f median %.2f max %.2f s" % (ages[0], statistics.median(ages), ages[-1]))
PY
