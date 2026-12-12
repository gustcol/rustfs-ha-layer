#!/usr/bin/env bash
# Step 2: full backup primary -> target with rclone sync, then verify three ways:
# rclone check (hash mode), rclone check --download, and an independent client against the manifest.
# Also measures request counts (second run into an emptied target) and a plain-directory target.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
run="$here/run-backup.sh"
IFS=, read -r -a buckets <<<"$TENANTS"

log "2a: full backup, timing run (no request dump)"
RUN_ID=full-timing VERIFY=none timed full-backup-s3 "$run" || true
cp "$WORK_DIR/backup-logs/full-timing/summary.tsv" "$RESULTS/02a-full-timing.tsv"

log "2b: rclone check, hash mode, then --download mode"
"$here/02b-check-timing.sh"

log "2c: independent verification of the target against the manifest"
verify_s3 target v0 full-target || log "independent verification FAILED"

log "2d: repeat full backup into an emptied target with request counting"
for b in "${buckets[@]}"; do purge_bucket target "$b"; done
purge_bucket target rustfs-backup-archive
RUN_ID=full-counted COUNT_REQUESTS=1 VERIFY=none timed full-backup-s3-counted "$run" || true
cp "$WORK_DIR/backup-logs/full-counted/summary.tsv" "$RESULTS/02d-full-counted.tsv"
for b in "${buckets[@]}"; do
  { echo "bucket $b"; cat "$WORK_DIR/backup-logs/full-counted/$b.requests.txt"; } >> "$RESULTS/02d-requests.txt"
done

log "2e: full backup to a plain directory target"
rm -rf "${FS_TARGET:?}"
RUN_ID=full-fs DST_TYPE=local VERIFY=none timed full-backup-fs "$run" || true
cp "$WORK_DIR/backup-logs/full-fs/summary.tsv" "$RESULTS/02e-full-fs.tsv"
use_s3 primary
PY_EXTRA_DOCKER_ARGS="-v $FS_TARGET:/fs:ro" timed verify-fs-target py_run verify-fs --manifest-dir /work/manifests/v0 --root /fs/current \
  > "$RESULTS/verify-fs-target.json" || log "fs verification FAILED"
tr ',' '\n' < "$RESULTS/verify-fs-target.json" | head -5 >&2
