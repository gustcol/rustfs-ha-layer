#!/usr/bin/env bash
# Shared body of the "something between A and B fails for a while" tests.
# Source after lib.sh. Caller defines CUT_CMD and RESTORE_CMD (shell functions)
# and calls run_outage NAME.

snap() { s3 a metrics --bucket "$BUCKET" >"$RESULTS_LOCAL/$1-metrics-$2.json" || true; }

target_state() { s3 a listtargets --bucket "$BUCKET" | python3 -c '
import json, sys
d = json.load(sys.stdin)
for t in d["targets"]:
    print({k: t.get(k) for k in ("isOnline", "lastOnline", "totalDowntime")})'; }

# run_outage NAME DOWN_SECONDS
run_outage() {
  local name=$1 down=$2 M="manifests/$1.csv" acked t_cut t_restore wl expect i
  ra rm -f "$M"

  log "[$name] baseline: 20 objects while everything is up"
  ra python3 scripts/s3tool.py lag --bucket "$BUCKET" --prefix "$name/base/" --mode paced --n 20 --size 1024 \
    --interval 0.2 --poll 0.05 --manifest "$M" >/dev/null
  s3 a put --bucket "$BUCKET" --key "$name/to-delete" --data "delete me during the outage" --manifest "$M" >/dev/null
  sleep 3
  snap "$name" before

  log "[$name] cutting"
  t_cut=$(now)
  echo "$t_cut" >"$RESULTS_LOCAL/$name-t-cut.txt"
  "$CUT_CMD"

  log "[$name] writing to A for $down s: 1 KB objects (about 2/s), three 10 MB objects, one delete marker, one overwrite"
  s3 a writeloop --bucket "$BUCKET" --prefix "$name/out/" --manifest "$M" --size 1024 --duration "$down" \
    --interval 0.4 >"$RESULTS_LOCAL/$name-writeloop.json" &
  wl=$!
  sleep 5
  for i in 1 2 3; do
    s3 a put --bucket "$BUCKET" --key "$name/big-$i" --size 10485760 --manifest "$M" >/dev/null
  done
  s3 a delete --bucket "$BUCKET" --key "$name/to-delete" --manifest "$M" >/dev/null
  s3 a put --bucket "$BUCKET" --key "$name/base/000000" --data "overwritten during outage" --manifest "$M" >/dev/null
  sleep $((down / 2))
  snap "$name" mid-outage
  target_state | tee "$RESULTS_LOCAL/$name-target-state-mid.txt" || true
  s3 a head --bucket "$BUCKET" --key "$name/big-1" | tee "$RESULTS_LOCAL/$name-head-during-outage.json"
  wait "$wl"
  snap "$name" end-outage
  acked=$(ra python3 -c "
import csv
print(sum(1 for r in csv.DictReader(open('$M')) if r['op']=='put'))")
  log "[$name] acknowledged puts in the manifest: $acked"

  log "[$name] restoring"
  t_restore=$(now)
  echo "$t_restore" >"$RESULTS_LOCAL/$name-t-restore.txt"
  "$RESTORE_CMD"

  expect=$(ra python3 -c "
import csv
print(sum(1 for r in csv.DictReader(open('$M')) if r['key'].startswith('$name/out/') and r['op']=='put'))")
  log "[$name] watching B for $expect outage-window objects (up to 1500 s)"
  s3 b watch --bucket "$BUCKET" --prefix "$name/out/" --expect "$expect" --timeout 1500 --interval 5 \
    >"$RESULTS_LOCAL/$name-watch.json" || true
  python3 - "$RESULTS_LOCAL/$name-watch.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print("expected", d["expect"], "final", d["final"], "seconds after the restore command returned:", d["seconds_to_complete"])
print("samples (seconds, count):", d["samples"][:4], "...", d["samples"][-2:])
PY
  target_state | tee "$RESULTS_LOCAL/$name-target-state-after.txt" || true

  log "[$name] final comparison"
  s3 a verify --bucket "$BUCKET" --site b --manifest "$M" --report "manifests/$name-verify.json" \
    | tee "$RESULTS_LOCAL/$name-verify.json" || true
  s3 a compare --bucket "$BUCKET" --prefix "$name/" --sha | tee "$RESULTS_LOCAL/$name-compare.json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("A:", d["src_versions"], "B:", d["dst_versions"], "missing on B:", len(d["missing_on_dst"]),
      "extra on B:", len(d["extra_on_dst"]), "diffs:", len(d["field_diffs"]), "status on A:", d["src_replication_status"])'
  snap "$name" after
}
