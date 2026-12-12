#!/usr/bin/env bash
# Step 3: incremental backup after changing 1% of the objects, deleting 1% and adding 1%.
# Then the delete guards: a mass delete on the source must not wipe the backup silently.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
run="$here/run-backup.sh"

log "3a: mutate the primary (1% change, 1% delete, 1% add)"
use_s3 primary
py_run mutate --manifest-dir /work/manifests/v0 --out-dir /work/manifests/v1 --percent 1 --seed inc1 --tag inc1 | tee "$RESULTS/03a-mutate.json"

log "3b: incremental backup (run inc1), request counting on"
RUN_ID=inc1 COUNT_REQUESTS=1 VERIFY=hash timed incremental-backup "$run" || log "incremental backup returned non-zero"
cp "$WORK_DIR/backup-logs/inc1/summary.tsv" "$RESULTS/03b-inc1.tsv"
for b in tenant-a tenant-b tenant-c tenant-d; do { echo "bucket $b"; cat "$WORK_DIR/backup-logs/inc1/$b.requests.txt"; } >> "$RESULTS/03b-requests.txt"; done

log "3c: independent check of target against the new manifest, and of the archive area"
verify_s3 target v1 inc1-target || log "target does not match v1"
use_s3 primary
py_run archive-manifest --before /work/manifests/v0 --after /work/manifests/v1 --run inc1 --out-dir /work/manifests/v0-archive-inc1 | tee "$RESULTS/03c-archive-expected.json"
verify_s3 target v0-archive-inc1 inc1-archive --ignore-extra "_inventory/" || log "archive area does not match"

log "3d: delete guards on a throwaway bucket (tenant-x)"
define_root_remotes
rclone_run copy primary:tenant-d primary:tenant-x --include "tenant-d/docs/2026/*/doc-0[0-3]*" --transfers 16 -q 2>&1 | tail -1 || true
before="$(rclone_run size primary:tenant-x --json | grep -o '"count":[0-9]*' | cut -d: -f2)"
echo "tenant-x objects on primary: $before" | tee "$RESULTS/03d-guard.txt"
RUN_ID=x1 VERIFY=none BUCKETS=tenant-x "$run" || true
define_root_remotes
x_after_base="$(rclone_run size target:tenant-x --json | grep -o '"count":[0-9]*' | cut -d: -f2)"
echo "tenant-x objects on target after baseline: $x_after_base" | tee -a "$RESULTS/03d-guard.txt"

rclone_run delete primary:tenant-x --include "*[0-4].pdf" -q 2>&1 | tail -1 || true
src_now="$(rclone_run size primary:tenant-x --json | grep -o '"count":[0-9]*' | cut -d: -f2)"
echo "tenant-x objects on primary after mass delete: $src_now" | tee -a "$RESULTS/03d-guard.txt"

rc=0; RUN_ID=x2 VERIFY=none BUCKETS=tenant-x "$run" 2> "$RESULTS/03d-x2.log" || rc=$?
echo "x2 default guard: exit=$rc (expect 3)" | tee -a "$RESULTS/03d-guard.txt"
define_root_remotes
echo "tenant-x objects on target after x2: $(rclone_run size target:tenant-x --json | grep -o '"count":[0-9]*' | cut -d: -f2)" | tee -a "$RESULTS/03d-guard.txt"

rc=0; RUN_ID=x3 VERIFY=none BUCKETS=tenant-x ALLOW_MASS_DELETE=1 MAX_DELETE_COUNT=50 "$run" 2> "$RESULTS/03d-x3.log" || rc=$?
echo "x3 guard bypassed, rclone --max-delete 50: exit=$rc (expect 2)" | tee -a "$RESULTS/03d-guard.txt"
define_root_remotes
echo "tenant-x objects on target after x3: $(rclone_run size target:tenant-x --json | grep -o '"count":[0-9]*' | cut -d: -f2)" | tee -a "$RESULTS/03d-guard.txt"
echo "tenant-x objects in archive x3: $(rclone_run size target:rustfs-backup-archive/tenant-x/x3 --json 2>/dev/null | grep -o '"count":[0-9]*' | cut -d: -f2)" | tee -a "$RESULTS/03d-guard.txt"

rc=0; RUN_ID=x4 VERIFY=hash BUCKETS=tenant-x ALLOW_MASS_DELETE=1 MAX_DELETE_COUNT=100000 "$run" 2> "$RESULTS/03d-x4.log" || rc=$?
echo "x4 deliberate mass delete: exit=$rc (expect 0)" | tee -a "$RESULTS/03d-guard.txt"
define_root_remotes
echo "tenant-x objects on target after x4: $(rclone_run size target:tenant-x --json | grep -o '"count":[0-9]*' | cut -d: -f2)" | tee -a "$RESULTS/03d-guard.txt"
echo "tenant-x objects in archive x3+x4: $(rclone_run size target:rustfs-backup-archive/tenant-x --json 2>/dev/null | grep -o '"count":[0-9]*' | cut -d: -f2)" | tee -a "$RESULTS/03d-guard.txt"
