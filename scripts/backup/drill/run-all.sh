#!/usr/bin/env bash
# Runs the whole drill in order. Run from the drill directory (it holds .env, work/ and fs-target/).
# Each step is also runnable alone. Results land in work/results.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export DRILL_DIR="${DRILL_DIR:-$PWD}"
for step in 00-up 01-seed 02-full-backup 03-incremental 04-metadata 05-versioning 06-objectlock 07-restore 08-failures 09-consistency 10-cold-copy; do
  echo "=== $step ==="
  "$here/$step.sh"
done
echo "Drill finished. Remove everything with drill/99-down.sh"
