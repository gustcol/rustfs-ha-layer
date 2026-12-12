#!/usr/bin/env bash
# Test 3: replication lag, measured from the PUT acknowledgement on A until the
# object is readable on B. Both timestamps come from one client on one host, so
# no clock sync is involved. Requires t1_setup.sh.
#
#   t3_lag.sh            full run (about 10 minutes)
#   QUICK=1 t3_lag.sh    smaller counts, for a smoke run
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

q=${QUICK:-0}
n_small=100; n_10mb=20; n_100mb=8; n_burst=2000; n_burst_1mb=300
if [ "$q" = 1 ]; then n_small=10; n_10mb=3; n_100mb=1; n_burst=200; n_burst_1mb=30; fi

run_lag() { # NAME args...
  local name=$1 out
  shift
  log "lag run: $name"
  s3 a metrics --bucket "$BUCKET" >"$RESULTS_LOCAL/t3-$name-metrics-before.json" || true
  out=$(ra python3 scripts/s3tool.py lag --bucket "$BUCKET" --lag-csv "results/t3-$name.csv" "$@")
  echo "$out" | tee "$RESULTS_LOCAL/t3-$name.json"
  s3 a metrics --bucket "$BUCKET" >"$RESULTS_LOCAL/t3-$name-metrics-after.json" || true
}

run_lag small-paced --prefix "t3/small/" --mode paced --n "$n_small" --size 1024 --interval 1 --poll 0.02 --status-poll
run_lag 10MB-paced --prefix "t3/10mb/" --mode paced --n "$n_10mb" --size 10485760 --interval 2 --poll 0.05 --status-poll
run_lag 100MB-paced --prefix "t3/100mb/" --mode paced --n "$n_100mb" --size 104857600 --interval 5 --poll 0.1 --status-poll --timeout 600
run_lag burst-1KB --prefix "t3/burst/" --mode burst --n "$n_burst" --size 1024 --workers 16 --poll 0.05 --timeout 900
run_lag burst-1MB --prefix "t3/burst1m/" --mode burst --n "$n_burst_1mb" --size 1048576 --workers 8 --poll 0.1 --timeout 900
log "done"
