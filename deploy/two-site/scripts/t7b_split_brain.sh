#!/usr/bin/env bash
# Test 7b: active-active split brain. Both sites replicate to each other; the
# link is cut in both directions; the same keys are written on both sides; the
# link is restored. Which version wins, and is any version lost?
# Requires t1_setup.sh both.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

P=t7b/
log "baseline: one object each way, and keys that will be deleted or overwritten during the partition"
s3 a put --bucket "$BUCKET" --key "${P}from-a" --data "from a" >/dev/null
s3 b put --bucket "$BUCKET" --key "${P}from-b" --data "from b" >/dev/null
s3 a put --bucket "$BUCKET" --key "${P}del-vs-write" --data "exists before partition" >/dev/null
s3 a put --bucket "$BUCKET" --key "${P}del-after-write" --data "exists before partition" >/dev/null
wait_for 60 1 s3 b head --bucket "$BUCKET" --key "${P}from-a"
wait_for 60 1 s3 a head --bucket "$BUCKET" --key "${P}from-b"
wait_for 60 1 s3 b head --bucket "$BUCKET" --key "${P}del-after-write"
sleep 10
log "loop check: versions of the baseline keys on both sites (a ping-pong would show extra versions)"
for site in a b; do s3 "$site" versions --bucket "$BUCKET" --prefix "$P" | sed "s/^/$site: /"; done | tee "$RESULTS_LOCAL/t7b-baseline-versions.txt"

log "partition: cutting both directions"
relay_ctl a stop
relay_ctl b stop
sleep 15 # let each side notice its target is offline

log "writing the same keys on both sides"
ra python3 scripts/s3tool.py splitwrite --bucket "$BUCKET" --prefix "$P" --n 40 --gap 2 --out results/t7b-writes.json
ra cat results/t7b-writes.json >"$RESULTS_LOCAL/t7b-writes.json"
for site in a b; do
  s3 "$site" metrics --bucket "$BUCKET" >"$RESULTS_LOCAL/t7b-metrics-$site-partitioned.json" || true
done

log "healing the partition"
relay_ctl a start
relay_ctl b start
ev_heal=$(now)
t0=$SECONDS
while [ $((SECONDS - t0)) -lt 1200 ]; do
  r=$(s3 a compare --bucket "$BUCKET" --prefix "$P" || true)
  line=$(echo "$r" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("A", d["src_versions"], "B", d["dst_versions"], "missing on B", len(d["missing_on_dst"]), "extra on B", len(d["extra_on_dst"]), "diffs", len(d["field_diffs"]))' 2>/dev/null || echo "compare failed")
  echo "after $((SECONDS - t0)) s: $line"
  [ "$(echo "$r" | json_get identical 2>/dev/null)" = True ] && break
  sleep 10
done
python3 -c "print('heal to identical version sets: about %.0f s after the relays were restarted' % (__import__('time').time() - $ev_heal))" \
  | tee "$RESULTS_LOCAL/t7b-heal-seconds.txt"

log "evaluating every key"
ra python3 scripts/s3tool.py splitreport --bucket "$BUCKET" --prefix "$P" --in results/t7b-writes.json >"$RESULTS_LOCAL/t7b-report.json"
python3 - "$RESULTS_LOCAL/t7b-report.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print("group summary (keys, sites agree on latest, later writer won, both sites hold the same number of versions >= 2):")
for g, s in sorted(d["summary"].items()):
    print("  ", g, s)
for r in d["rows"]:
    if r["group"] in ("del-vs-write", "del-after-write"):
        print("  ", r["group"], "latest on A:", r["latest_a"], "| latest on B:", r["latest_b"], "| versions A/B:", r["n_a"], r["n_b"])
PY
s3 a compare --bucket "$BUCKET" --prefix "$P" --sha | tee "$RESULTS_LOCAL/t7b-compare.json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("final compare: identical", d["identical"], "A", d["src_versions"], "B", d["dst_versions"], "diffs", len(d["field_diffs"]), "status on A", d["src_replication_status"], "status on B", d["dst_replication_status"])'
