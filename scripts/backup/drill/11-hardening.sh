#!/usr/bin/env bash
# Step 11: the hardened backup path on a fresh repository.
#  a full backup with manifests (versioning mode), b cost of verification, c corruption of a
#  multipart object and of a single-part object in the copy: detect and repair, d incremental
#  with a separate verified delete phase and a point-in-time restore from versions,
#  e delete guard retest, f object lock settings recorded and re-applied, g xattr probe.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
run="$here/run-backup.sh"
out="$RESULTS/11-hardening.txt"
: > "$out"
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
count() { rclone_run size "$1" --json 2>/dev/null | grep -o '"count":[0-9]*' | cut -d: -f2; }
define_root_remotes
IFS=, read -r -a buckets <<<"$TENANTS"
only="${ONLY:-abcdefg}"
export VERIFY_TARGET_PRESENT=1

if [[ "$only" == *a* ]]; then
  say "== 11a full backup into an empty repository (versioning mode, hash manifests)"
  for b in "${buckets[@]}"; do purge_bucket target "$b"; done
  purge_bucket target rustfs-backup-archive
  rc=0; RUN_ID=h1 "$run" > "$RESULTS/11a-h1.out" 2>&1 || rc=$?
  say "h1 exit=$rc"; cat "$WORK_DIR/backup-logs/h1/summary.tsv" | tee -a "$out" >&2
  rc=0; verify_s3 target v1 h1-target || rc=$?
  say "independent verify of the copy against manifest v1: exit=$rc"
  say "manifest files in the repository:"
  rclone_run lsf "target:rustfs-backup-archive/_inventory/h1" 2>/dev/null | tr '\n' ' ' | tee -a "$out" >&2; echo >&2
fi

if [[ "$only" == *b* ]]; then
  say "== 11b cost of periodic verification"
  for mode in quick full; do
    t0="$(now_s)"; rc=0
    FROM_TYPE=s3 FROM_ENDPOINT="$TARGET_URL" FROM_ACCESS_KEY="$TARGET_ACCESS_KEY" FROM_SECRET_KEY="$TARGET_SECRET_KEY" \
      BUCKETS="$TENANTS" "$here/../verify.sh" --mode "$mode" > "$RESULTS/11b-verify-$mode.out" 2>&1 || rc=$?
    say "verify.sh --mode $mode: exit=$rc wall=$(elapsed_since "$t0")s"
    cat "$WORK_DIR"/verify-logs/*/report.tsv 2>/dev/null | tail -5 >> "$out" || true
  done
fi

if [[ "$only" == *c* ]]; then
  say "== 11c same-size corruption of the copy: one multipart-source object, one single-part object"
  use_s3 target
  py_run put tenant-a tenant-a/archive/big-1.bin --size 104857600 --gen 77 --content-type application/octet-stream | tr ',' ' ' | cut -c1-120 | tee -a "$out" >&2
  py_run put tenant-d tenant-d/docs/2026/04/doc-000003.pdf --size 208347 --gen 77 --content-type application/pdf --meta tenant-id=tenant-d | tr ',' ' ' | cut -c1-120 | tee -a "$out" >&2
  say "-- plain rclone sync --checksum, as before: does it notice?"
  printf 'tenant-a/archive/big-1.bin\ntenant-d/docs/2026/04/doc-000003.pdf\n' > "$WORK_DIR/c-both.lst"
  rclone_run copy primary:tenant-a target:tenant-a --files-from-raw /work/c-both.lst --checksum --metadata -v --use-json-log --stats 1h --log-file /work/results/11c-plain.log || true
  say "plain sync transfers (tenant-a object only is in this bucket): $(grep '"stats":{' "$RESULTS/11c-plain.log" | tail -1 | grep -o '"transfers":[0-9]*')"
  say "-- verify.sh quick on the damaged copy"
  rc=0; FROM_TYPE=s3 FROM_ENDPOINT="$TARGET_URL" FROM_ACCESS_KEY="$TARGET_ACCESS_KEY" FROM_SECRET_KEY="$TARGET_SECRET_KEY" \
    BUCKETS=tenant-a,tenant-d "$here/../verify.sh" --mode quick > "$RESULTS/11c-verify-quick.out" 2>&1 || rc=$?
  say "verify.sh quick: exit=$rc (expect 4)"; tail -3 "$RESULTS/11c-verify-quick.out" | cut -c1-200 | tee -a "$out" >&2
  say "-- backup with REPAIR=0: must report the mismatch and skip deletions"
  rc=0; RUN_ID=h2 REPAIR=0 BUCKETS=tenant-a,tenant-d "$run" > "$RESULTS/11c-h2.out" 2>&1 || rc=$?
  say "h2 (REPAIR=0) exit=$rc (expect 4)"; grep -E "MISMATCH|do not match" "$RESULTS/11c-h2.out" | cut -c1-220 | tee -a "$out" >&2
  say "-- backup with REPAIR=1 (default): detect, re-copy, re-verify"
  rc=0; RUN_ID=h3 BUCKETS=tenant-a,tenant-d "$run" > "$RESULTS/11c-h3.out" 2>&1 || rc=$?
  say "h3 exit=$rc (expect 0)"; grep -E "repaired|do not match" "$RESULTS/11c-h3.out" | cut -c1-220 | tee -a "$out" >&2
  cat "$WORK_DIR/backup-logs/h3/summary.tsv" | tee -a "$out" >&2
  rc=0; verify_s3 target v1 h3-target --bucket tenant-a,tenant-d || rc=$?
  say "independent verify after repair: exit=$rc"
fi

if [[ "$only" == *d* ]]; then
  say "== 11d incremental (1/1/1 percent) with the separate delete phase, then point in time from versions"
  use_s3 primary
  py_run mutate --manifest-dir /work/manifests/v1 --out-dir /work/manifests/v2 --percent 1 --seed inc2 --tag inc2 | tee -a "$out" >&2
  rc=0; RUN_ID=h4 BUCKETS="$TENANTS" "$run" > "$RESULTS/11d-h4.out" 2>&1 || rc=$?
  say "h4 exit=$rc"; cat "$WORK_DIR/backup-logs/h4/summary.tsv" | tee -a "$out" >&2
  rc=0; verify_s3 target v2 h4-target || rc=$?
  say "independent verify of the copy against manifest v2: exit=$rc"
  use_s3 target
  say "versions kept on the copy for tenant-a: $(py_run ls tenant-a --versions 2>/dev/null | grep -c '"latest": false') older versions, $(py_run ls tenant-a --versions 2>/dev/null | grep -c '"marker": true') delete markers"
  say "-- point in time: restore tenant-a as of run h3 (state of manifest v1) into an empty server"
  purge_bucket restore tenant-a
  t0="$(now_s)"; rc=0
  RESTORE_ID=h4-pit "$here/run-restore.sh" --bucket tenant-a --at h3 > "$RESULTS/11d-pit.out" 2>&1 || rc=$?
  say "restore --at h3 exit=$rc wall=$(elapsed_since "$t0")s"; tail -3 "$RESULTS/11d-pit.out" | cut -c1-200 | tee -a "$out" >&2
  rc=0; use_s3 restore; py_run verify --manifest-dir /work/manifests/v1 --bucket tenant-a > "$RESULTS/11d-pit-verify.json" || rc=$?
  say "independent verify of the PIT restore against manifest v1 (tenant-a): exit=$rc $(cut -c1-120 "$RESULTS/11d-pit-verify.json")"
  say "-- latest state restore of tenant-a, manifest-verified"
  purge_bucket restore tenant-a
  rc=0; RESTORE_ID=h4-latest "$here/run-restore.sh" --bucket tenant-a > "$RESULTS/11d-latest.out" 2>&1 || rc=$?
  say "restore latest exit=$rc"; tail -2 "$RESULTS/11d-latest.out" | cut -c1-200 | tee -a "$out" >&2
fi

if [[ "$only" == *e* ]]; then
  say "== 11e delete guard retest: a mass delete must leave the copy untouched"
  purge_bucket primary tenant-x; purge_bucket target tenant-x
  use_s3 primary; py_run req PUT /tenant-x | head -1 >&2
  rclone_run copy primary:tenant-d primary:tenant-x --include "tenant-d/docs/2026/*/doc-0[0-3]*" --transfers 16 -q 2>&1 | grep -v NOTICE || true
  say "tenant-x on primary: $(count primary:tenant-x)"
  RUN_ID=x1 BUCKETS=tenant-x "$run" > "$RESULTS/11e-x1.out" 2>&1 || true
  rclone_run delete primary:tenant-x --include "*[0-4].pdf" -q 2>&1 | grep -v NOTICE || true
  say "after mass delete on primary: $(count primary:tenant-x); copy holds $(count target:tenant-x)"
  rc=0; RUN_ID=x2 BUCKETS=tenant-x MAX_DELETE_COUNT=50 "$run" > "$RESULTS/11e-x2.out" 2>&1 || rc=$?
  say "x2 (limit 50, previously 18 objects were deleted before rclone aborted): exit=$rc, copy holds $(count target:tenant-x)"
  rc=0; RUN_ID=x3 BUCKETS=tenant-x ALLOW_MASS_DELETE=1 "$run" > "$RESULTS/11e-x3.out" 2>&1 || rc=$?
  say "x3 (bypass, deliberate): exit=$rc, copy holds $(count target:tenant-x); $(tail -2 "$WORK_DIR/backup-logs/x3/summary.tsv" | tail -1)"
  use_s3 target
  say "deleted objects remain as versions behind markers: $(py_run ls tenant-x --versions 2>/dev/null | grep -c '"marker": true') delete markers"
fi

if [[ "$only" == *f* ]]; then
  say "== 11f object lock settings recorded and re-applied"
  purge_bucket target tenant-lock; purge_bucket restore tenant-lock
  rc=0; RUN_ID=l1 BUCKETS=tenant-lock "$run" > "$RESULTS/11f-l1.out" 2>&1 || rc=$?
  say "backup of tenant-lock exit=$rc"
  say "recorded lock file in the repository:"
  rclone_run cat "target:rustfs-backup-archive/_inventory/l1/tenant-lock.locks" 2>/dev/null | cut -f1,3,4,5,6 | tee -a "$out" >&2 || say "(none)"
  rc=0; RESTORE_ID=l1-r "$here/run-restore.sh" --bucket tenant-lock > "$RESULTS/11f-restore.out" 2>&1 || rc=$?
  say "restore exit=$rc"; grep -E "applied|MISMATCH|manifest" "$RESULTS/11f-restore.out" | cut -c1-200 | tee -a "$out" >&2
  use_s3 restore
  for k in gov.txt comp.txt hold.txt free.txt; do
    say "restored $k: $(py_run req HEAD "/tenant-lock/$k" | grep -E '^HEAD|lock' | tr '\n' ' ')"
  done
fi

if [[ "$only" == *g* ]]; then
  say "== 11g extended attribute probe"
  say "tmpfs (docker --tmpfs): $(PY_EXTRA_DOCKER_ARGS='--tmpfs /probe:size=8m' py_run xattr-probe /probe && echo supported || echo NOT-supported)"
  say "-- simulated filesystem without xattrs: backup to a directory must refuse"
  mkdir -p "$DRILL_DIR/fs-noxattr"
  rc=0; XATTR_PROBE_FORCE_FAIL=1 DST_TYPE=local DST_LOCAL_DIR="$DRILL_DIR/fs-noxattr" RUN_ID=nx1 BUCKETS=tenant-meta "$run" > "$RESULTS/11g-nx1.out" 2>&1 || rc=$?
  say "refused: exit=$rc (expect 1)"; grep ERROR "$RESULTS/11g-nx1.out" | cut -c1-260 | tee -a "$out" >&2
  rc=0; XATTR_PROBE_FORCE_FAIL=1 ALLOW_NO_XATTR=1 DST_TYPE=local DST_LOCAL_DIR="$DRILL_DIR/fs-noxattr" RUN_ID=nx2 BUCKETS=tenant-meta "$run" > "$RESULTS/11g-nx2.out" 2>&1 || rc=$?
  say "with ALLOW_NO_XATTR=1: exit=$rc"; grep WARNING "$RESULTS/11g-nx2.out" | cut -c1-200 | tee -a "$out" >&2
  rm -rf "$DRILL_DIR/fs-noxattr"
fi
