#!/usr/bin/env bash
# Test 1b: which IAM actions does the replication user on the destination need?
# Starts from the full policy in policies/replication-target.json, removes one
# action at a time, and replicates a small workload (single PUT, multipart PUT,
# tag update, delete marker, version delete). Uses its own bucket pair and the
# b-app credential as the destination user, so it does not touch other tests.
#   t1b_least_privilege.sh [WAIT_SECONDS] [ACTION,ACTION,...]
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

wait_s=${1:-30}
only=${2:-}
args=("$BUCKET-lp" compose/policies/replication-target.json "$wait_s" "$only" "$RELAY_GW" "$RELAY_PORT_A")
if [ -z "$only" ]; then args=("$BUCKET-lp" compose/policies/replication-target.json "$wait_s"); fi
ra python3 scripts/leastpriv.py "${args[@]}" | tee "$RESULTS_LOCAL/t1b-least-privilege.jsonl"
