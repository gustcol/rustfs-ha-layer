#!/usr/bin/env bash
# Step 6: object lock and retention. Does the server accept it, and does a backup/restore
# reproduce the retention settings?
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
out="$RESULTS/06-objectlock.txt"
: > "$out"
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
define_root_remotes
NS='xmlns="http://s3.amazonaws.com/doc/2006-03-01/"'
until_date="$(date -u -d '+7 days' '+%Y-%m-%dT%H:%M:%S.000Z')"
short_date="$(date -u -d '+10 minutes' '+%Y-%m-%dT%H:%M:%S.000Z')"

purge_bucket primary tenant-lock; purge_bucket target tenant-lock; purge_bucket restore tenant-lock
use_s3 primary
say "== create bucket with object lock enabled"
py_run req PUT /tenant-lock -H "x-amz-bucket-object-lock-enabled:true" | tee -a "$out" | head -3 >&2
say "-- GET object-lock configuration"
py_run req GET "/tenant-lock?object-lock" | tee -a "$out" >&2
say "-- GET versioning (lock normally forces versioning on)"
py_run req GET "/tenant-lock?versioning" | tail -2 | tee -a "$out" >&2

say "== objects with retention"
py_run put tenant-lock gov.txt --size 20000 --content-type text/plain --meta k=gov | tee -a "$out" >&2
py_run put tenant-lock comp.txt --size 21000 --content-type text/plain --meta k=comp | tee -a "$out" >&2
py_run put tenant-lock hold.txt --size 22000 --content-type text/plain --meta k=hold | tee -a "$out" >&2
py_run put tenant-lock free.txt --size 23000 --content-type text/plain --meta k=free | tee -a "$out" >&2
py_run put tenant-lock del.txt --size 24000 --content-type text/plain --meta k=del | tee -a "$out" >&2
py_run req PUT "/tenant-lock/gov.txt?retention" --body "<Retention $NS><Mode>GOVERNANCE</Mode><RetainUntilDate>$until_date</RetainUntilDate></Retention>" | head -1 | tee -a "$out" >&2
py_run req PUT "/tenant-lock/del.txt?retention" --body "<Retention $NS><Mode>GOVERNANCE</Mode><RetainUntilDate>$until_date</RetainUntilDate></Retention>" | head -1 | tee -a "$out" >&2
py_run req PUT "/tenant-lock/comp.txt?retention" --body "<Retention $NS><Mode>COMPLIANCE</Mode><RetainUntilDate>$short_date</RetainUntilDate></Retention>" | head -1 | tee -a "$out" >&2
py_run req PUT "/tenant-lock/hold.txt?legal-hold" --body "<LegalHold $NS><Status>ON</Status></LegalHold>" | head -1 | tee -a "$out" >&2
for k in gov comp hold free del; do
  say "-- HEAD $k.txt: $(py_run req HEAD "/tenant-lock/$k.txt" | grep -E 'lock|legal|retain' | tr '\n' ' ')"
done
say "-- DELETE of a locked object (version-less delete creates a marker; versioned delete must be refused)"
py_run req DELETE "/tenant-lock/del.txt" | head -2 | tee -a "$out" >&2
vid="$(py_run ls tenant-lock --versions 2>/dev/null | grep '"del.txt"' | grep -v '"marker": true' | head -1 | python3 -c 'import sys,json;print(json.loads(sys.stdin.readline())["version_id"])')"
say "-- DELETE del.txt versionId=$vid"
py_run req DELETE "/tenant-lock/del.txt?versionId=$vid" | head -4 | tee -a "$out" >&2
say "-- same delete with the governance bypass header"
py_run req DELETE "/tenant-lock/del.txt?versionId=$vid" -H "x-amz-bypass-governance-retention:true" | head -2 | tee -a "$out" >&2

say "== backup into a plain target bucket"
rclone_run sync primary:tenant-lock target:tenant-lock --checksum --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
use_s3 target
for k in gov comp hold free del; do
  say "-- target HEAD $k.txt: $(py_run req HEAD "/tenant-lock/$k.txt" | grep -E 'lock|legal|retain|^HEAD' | tr '\n' ' ')"
done

say "== restore into an object-lock bucket (no default rule) and compare"
use_s3 restore
py_run req PUT /tenant-lock -H "x-amz-bucket-object-lock-enabled:true" | head -1 | tee -a "$out" >&2
rclone_run sync target:tenant-lock restore:tenant-lock --checksum --metadata -q 2>&1 | grep -v NOTICE | tee -a "$out" || true
for k in gov comp hold free del; do
  say "-- restored HEAD $k.txt: $(py_run req HEAD "/tenant-lock/$k.txt" | grep -E 'lock|legal|retain|^HEAD' | tr '\n' ' ')"
done

say "== backup target as WORM: lock-enabled bucket with a default retention rule"
use_s3 target
py_run req PUT /tenant-lock-worm -H "x-amz-bucket-object-lock-enabled:true" | head -1 | tee -a "$out" >&2
py_run req PUT "/tenant-lock-worm?object-lock" --body "<ObjectLockConfiguration $NS><ObjectLockEnabled>Enabled</ObjectLockEnabled><Rule><DefaultRetention><Mode>GOVERNANCE</Mode><Days>1</Days></DefaultRetention></Rule></ObjectLockConfiguration>" | head -3 | tee -a "$out" >&2
say "-- GET object-lock config back: $(py_run req GET '/tenant-lock-worm?object-lock' | tail -1)"
rc=0; rclone_run sync primary:tenant-lock target:tenant-lock-worm --checksum --metadata -v 2> "$RESULTS/06-worm-sync.log" || rc=$?
say "-- sync into WORM bucket exit=$rc; errors: $(grep -c 'ERROR' "$RESULTS/06-worm-sync.log")"
for k in gov free; do
  say "-- worm HEAD $k.txt: $(py_run req HEAD "/tenant-lock-worm/$k.txt" | grep -E 'lock|retain|^HEAD' | tr '\n' ' ')"
done
say "-- second sync after changing one object on the source (overwrite on a locked target version)"
use_s3 primary
py_run put tenant-lock free.txt --size 23500 --gen 1 --content-type text/plain --meta k=free2 | tee -a "$out" >&2
rc=0; rclone_run sync primary:tenant-lock target:tenant-lock-worm --checksum --metadata -v 2> "$RESULTS/06-worm-sync2.log" || rc=$?
say "-- second sync exit=$rc; errors: $(grep -c 'ERROR' "$RESULTS/06-worm-sync2.log")"
say "-- same with --backup-dir (move into archive of a locked object)"
py_run put tenant-lock free.txt --size 23600 --gen 2 --content-type text/plain --meta k=free3 | tee -a "$out" >&2
rc=0; rclone_run sync primary:tenant-lock target:tenant-lock-worm --checksum --metadata --backup-dir target:tenant-lock-worm-archive/run1 -v 2> "$RESULTS/06-worm-sync3.log" || rc=$?
say "-- third sync exit=$rc; errors: $(grep -c 'ERROR' "$RESULTS/06-worm-sync3.log")"
grep ERROR "$RESULTS/06-worm-sync3.log" | head -3 | cut -c1-250 | tee -a "$out" >&2 || true
