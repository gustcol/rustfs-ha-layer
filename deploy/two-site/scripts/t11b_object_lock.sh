#!/usr/bin/env bash
# Test 11b: Object Lock buckets: retention and legal hold at write time and changed
# later, deletes of locked versions, and a destination bucket without lock.
# Requires t1_setup.sh a2b (destination user).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=repl-lib.sh
. "$here/repl-lib.sh"

lb="$BUCKET-lock"

log "Object Lock: buckets created lock-enabled on both sites"
for s in a b; do
  s3 "$s" wipebucket --bucket "$lb" >/dev/null
  s3 "$s" raw PUT "/$lb" --header "x-amz-bucket-object-lock-enabled:true" --status-only
done
wire a b "$lb"
s3 a raw GET "/$lb?replication-check" | cut -c1-600 | tee "$RESULTS_LOCAL/t11-lock-check.json"
ra python3 scripts/lock_test.py "$lb" | tee "$RESULTS_LOCAL/t11-lock.jsonl"

log "Object Lock: source bucket with lock, destination bucket without lock"
nl="$BUCKET-nolock"
s3 a wipebucket --bucket "$nl" >/dev/null
s3 b wipebucket --bucket "$nl" >/dev/null
s3 a raw PUT "/$nl" --header "x-amz-bucket-object-lock-enabled:true" --status-only
create_versioned_bucket b "$nl"
arn=$(add_target a b "$nl")
add_rule a "$nl" "$arn" a-to-b-nolock
s3 a raw GET "/$nl?replication-check" | cut -c1-700 | tee "$RESULTS_LOCAL/t11-lock-check-mismatch.json"
s3 a put --bucket "$nl" --key locked --size 1024 --hdr "x-amz-object-lock-mode:GOVERNANCE" \
  --hdr "x-amz-object-lock-retain-until-date:$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%S.000Z"))')" >/dev/null
sleep 30
s3 a head --bucket "$nl" --key locked | cut -c1-400 | tee "$RESULTS_LOCAL/t11-lock-mismatch-head.json"
s3 b versions --bucket "$nl" | tee "$RESULTS_LOCAL/t11-lock-mismatch-b.txt"
