#!/usr/bin/env bash
# Test 1: versioned buckets on both sites, a least-privilege replication user on
# the destination, a remote target and a replication rule on the source.
#
#   t1_setup.sh a2b      A replicates to B
#   t1_setup.sh both     A replicates to B and B replicates to A (active-active)
#
# Optional: EXISTING=1 sets ExistingObjectReplication on the rules.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=repl-lib.sh
. "$here/repl-lib.sh"

mode=${1:-a2b}
existing=()
[ "${EXISTING:-0}" = 1 ] && existing=(--existing)

log "reset buckets on both sites"
reset_bucket a "$BUCKET"
reset_bucket b "$BUCKET"

log "destination user and target for A -> B"
setup_dest_user b "$BUCKET*"
wire a b "$BUCKET" ${existing[@]+"${existing[@]}"}
if [ "$mode" = both ]; then
  log "destination user and target for B -> A"
  setup_dest_user a "$BUCKET*"
  wire b a "$BUCKET" ${existing[@]+"${existing[@]}"}
fi

log "target check (writes and removes probe objects on the destination)"
s3 a raw GET "/$BUCKET?replication-check" | tee "$RESULTS_LOCAL/t1-replication-check-a.json"
if [ "$mode" = both ]; then
  s3 b raw GET "/$BUCKET?replication-check" | tee "$RESULTS_LOCAL/t1-replication-check-b.json"
fi

log "smoke test: one object A -> B"
out=$(s3 a put --bucket "$BUCKET" --key smoke/one --size 1024)
echo "$out"
vid=$(echo "$out" | json_get version_id)
if wait_for 60 1 s3 b head --bucket "$BUCKET" --key smoke/one --version-id "$vid"; then
  log "smoke object visible on B"
else
  log "smoke object NOT visible on B after 60 s"
  exit 1
fi
