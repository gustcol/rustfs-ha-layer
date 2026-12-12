#!/usr/bin/env bash
# Test 4: objects that existed before the replication rule was added.
#   bucket 1: rule without ExistingObjectReplication, nothing else (what does the scanner do?)
#   bucket 2: rule with ExistingObjectReplication, then a resync (PUT ?replication-reset)
#   bucket 3: delete markers that exist before the rule, existing-object replication plus resync
#             (does the resync deliver the markers? upstream issue 10298)
# All three run side by side. Requires t1_setup.sh (it creates the destination user).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=repl-lib.sh
. "$here/repl-lib.sh"

b1="$BUCKET-bf1"
b2="$BUCKET-bf2"
b3="$BUCKET-bf3"
n=${N_SMALL:-400}
sizes=${SIZES:-1024,10240,102400}
timeout=${WATCH_TIMEOUT:-1500}
big=${N_BIG:-5}

for b in "$b1" "$b2" "$b3"; do
  reset_bucket a "$b"
  reset_bucket b "$b"
done

fill() { # BUCKET
  local b=$1 m="manifests/t4-$1.csv"
  ra rm -f "$m"
  s3 a fill --bucket "$b" --prefix small/ --n "$n" --sizes "$sizes" --workers 8 --manifest "$m"
  s3 a fill --bucket "$b" --prefix big10/ --n "$big" --sizes 10485760 --workers 5 --manifest "$m"
  s3 a fill --bucket "$b" --prefix big100/ --n 1 --sizes 104857600 --workers 1 --manifest "$m"
}
log "filling both buckets before any rule exists"
fill "$b1"
fill "$b2"
expect=$((n + big + 1))

log "bucket 3: 30 keys kept, 30 keys deleted (delete markers) before any rule exists"
ra rm -f "manifests/t4-$b3.csv"
s3 a fill --bucket "$b3" --prefix keep/ --n 30 --sizes 1024 --workers 4 --manifest "manifests/t4-$b3.csv"
s3 a fill --bucket "$b3" --prefix del/ --n 30 --sizes 1024 --workers 4 --manifest "manifests/t4-$b3.csv"
s3 a massdelete --bucket "$b3" --prefix del/ >/dev/null

log "adding rules at the same moment"
t_rule=$(now)
arn1=$(add_target a b "$b1")
add_rule a "$b1" "$arn1" bf1-no-existing-flag
arn2=$(add_target a b "$b2")
add_rule a "$b2" "$arn2" bf2-existing --existing
arn3=$(add_target a b "$b3")
add_rule a "$b3" "$arn3" bf3-existing-with-markers --existing
echo "$t_rule" >"$RESULTS_LOCAL/t4-rule-epoch.txt"

log "start resync on bucket 2 (ExistingObjectReplication is enabled there)"
s3 a raw PUT "/$b2?replication-reset&arn=$arn2" --headers | tee "$RESULTS_LOCAL/t4-resync-start.txt"

log "start resync on bucket 3"
s3 a raw PUT "/$b3?replication-reset&arn=$arn3" --headers | tee "$RESULTS_LOCAL/t4-resync-start-bucket3.txt"

log "also try a resync on bucket 1, where the rule has no ExistingObjectReplication"
s3 a raw PUT "/$b1?replication-reset&arn=$arn1" --headers | tee "$RESULTS_LOCAL/t4-resync-bucket1.txt" || true

log "watching both destinations (up to $timeout s)"
w1="$RESULTS_LOCAL/t4-watch-bf1.json"
w2="$RESULTS_LOCAL/t4-watch-bf2.json"
s3 b watch --bucket "$b1" --expect "$expect" --timeout "$timeout" --interval 5 >"$w1" &
p1=$!
s3 b watch --bucket "$b2" --expect "$expect" --timeout "$timeout" --interval 5 >"$w2" &
p2=$!
s3 b watch --bucket "$b3" --count markers --expect 30 --timeout 300 --interval 5 >"$RESULTS_LOCAL/t4-watch-bf3-markers.json" &
p3=$!
rc1=0
rc2=0
wait "$p1" || rc1=$?
wait "$p2" || rc2=$?
wait "$p3" || true

s3 a raw GET "/$b2?replication-reset-status&arn=$arn2" | tee "$RESULTS_LOCAL/t4-resync-status.txt"
s3 a raw GET "/$b3?replication-reset-status&arn=$arn3" | tee "$RESULTS_LOCAL/t4-resync-status-bucket3.txt"
python3 - "$RESULTS_LOCAL/t4-watch-bf3-markers.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print("bucket 3: delete markers expected on B:", d["expect"], "seen:", d["final"], "complete in (s):", d["seconds_to_complete"])
PY
s3 a raw GET "/$b1?replication-reset-status&arn=$arn1" | tee "$RESULTS_LOCAL/t4-resync-status-bucket1.txt" || true

python3 - "$w1" "$w2" <<'PY'
import json, sys
for name, p in zip(("bucket 1 (rule only)", "bucket 2 (existing flag + resync)"), sys.argv[1:]):
    d = json.load(open(p))
    s = d["samples"]
    marks = {}
    for t, n in s:
        for frac in (0.25, 0.5, 0.9, 1.0):
            if n >= frac * d["expect"] and frac not in marks:
                marks[frac] = t
    print(name, "expected", d["expect"], "final", d["final"], "seconds_to_complete", d["seconds_to_complete"],
          "time to 25/50/90/100 percent:", [marks.get(f) for f in (0.25, 0.5, 0.9, 1.0)])
PY
log "bucket 1 exit $rc1, bucket 2 exit $rc2 (3 means not complete within the timeout)"
for b in "$b1" "$b2"; do
  s3 a verify --bucket "$b" --site b --manifest "manifests/t4-$b.csv" --head-only | tee "$RESULTS_LOCAL/t4-verify-$b.json" || true
done
