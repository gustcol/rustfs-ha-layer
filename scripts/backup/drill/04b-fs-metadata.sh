#!/usr/bin/env bash
# Step 4b: what survives a round trip through the plain-directory target. The seeded objects
# all have content types that match their file extensions, so this uses objects where they differ.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
out="$RESULTS/04b-fs-metadata.txt"
: > "$out"
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
define_root_remotes
purge_bucket primary tenant-meta; purge_bucket restore tenant-meta
use_s3 primary
py_run req PUT /tenant-meta | head -1 >&2
py_run put tenant-meta "a custom.dat" --size 30000 --content-type "application/x-custom-type" --meta k=v1 --meta "owner=alice" >/dev/null
py_run put tenant-meta "b-but-png.txt" --size 31000 --content-type "image/png" --meta k=v2 >/dev/null
py_run put tenant-meta "c-empty.bin" --size 0 --content-type "text/csv" --meta k=v3 >/dev/null
say "-- backup to the plain directory"
BUCKETS=tenant-meta DST_TYPE=local RUN_ID=meta-fs VERIFY=none "$here/run-backup.sh" 2>&1 | tail -2 | tee -a "$out" >&2 || true
say "-- what rclone reports for the stored files (lsjson with metadata)"
rclone_run_in lsjson "dst:/mnt/dst/current/tenant-meta" --metadata 2>/dev/null < /dev/null | tr ',' '\n' | grep -E 'Name|MimeType|content-type|"k"|owner' | tee -a "$out" >&2 || true
say "-- restore from the directory into the restore server"
FROM_TYPE=local RESTORE_ID=meta-r "$here/run-restore.sh" --bucket tenant-meta 2>&1 | tail -2 | tee -a "$out" >&2 || true
use_s3 restore
for k in "a custom.dat" "b-but-png.txt" "c-empty.bin"; do
  say "restored '$k': $(py_run req HEAD "/tenant-meta/$k" | grep -E 'content-type|x-amz-meta-(k|owner)' | tr '\n' ' ')"
done
use_s3 primary
for k in "a custom.dat" "b-but-png.txt" "c-empty.bin"; do
  say "original '$k': $(py_run req HEAD "/tenant-meta/$k" | grep -E 'content-type|x-amz-meta-(k|owner)' | tr '\n' ' ')"
done
