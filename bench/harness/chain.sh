#!/usr/bin/env bash
# Run paired suites one after another on this host (the hosts are shared, so never two at once).
# Usage: HOST_LABEL=host-a SERVER_IMAGE=... ./chain.sh WAIT_FILE suite [suite...]
# Waits until WAIT_FILE exists (the done marker of an earlier suite), then runs each suite and
# writes logs/<suite>.done with its exit code.
set -uo pipefail
HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_ROOT="${WORK_ROOT:-$HOME/rustfsha-encperf-20261212}"
wait_file="$1"
shift
while [ ! -e "$wait_file" ]; do sleep 20; done
for s in "$@"; do
    RUN_NAME="$s" SUITE="$s" REPS="${REPS:-7}" DURATION="${DURATION:-15}" WARMUP="${WARMUP:-3}" \
        "$HARNESS_DIR/paired.sh" > "$WORK_ROOT/logs/$s.log" 2>&1
    echo $? > "$WORK_ROOT/logs/$s.done"
done
