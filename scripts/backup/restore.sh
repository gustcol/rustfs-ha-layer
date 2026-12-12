#!/usr/bin/env bash
# Restore from a repository written by backup.sh, then verify against the repository's hash manifest.
#
#   restore.sh --list-runs --bucket B          show runs recorded for B
#   restore.sh --bucket B                      restore the whole bucket (latest backup state)
#   restore.sh --bucket B --prefix tenant-1/   restore one prefix
#   restore.sh --bucket B --object 'tenant-1/a b.pdf'   restore one object
#   restore.sh --bucket B --at RUN_ID          point in time: the state right after run RUN_ID
#   restore.sh --bucket B --at-time 'YYYY-MM-DD HH:MM:SS'   point in time (UTC); newest run at or before it
#
# Restore uses rclone copy, never sync, so it never deletes anything at the destination.
# Point in time works from the repository's own history: object versions (ARCHIVE_MODE=versioning)
# or the archive areas (backup-dir). Version ids and delete markers are not recreated: the result
# is the visible state at that time, written as new objects. Object-lock retention and legal hold
# recorded at backup time are re-applied to the restored current versions (RESTORE_LOCKS=auto|0|1).
#
# Repository (where the backup lives):  FROM_TYPE=s3|local, FROM_ENDPOINT/FROM_ACCESS_KEY/FROM_SECRET_KEY or FROM_LOCAL_DIR
# Destination (always S3):              TO_ENDPOINT TO_ACCESS_KEY TO_SECRET_KEY
# Optional: ARCHIVE_BUCKET, INTO_BUCKET (restore into a different bucket name), VERIFY (manifest|full|none),
#           RESTORE_LOCKS, TRANSFERS, CHECKERS, WORK_DIR, DOCKER_NETWORK
#
# Exit codes: 0 ok, 1 usage or configuration, 2 rclone failed, 4 verification mismatch,
#             5 verification could not run (rclone failed or did not confirm every key).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"
# shellcheck source=lib/repo.sh
. "$here/lib/repo.sh"
# shellcheck source=lib/manifest.sh
. "$here/lib/manifest.sh"

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

BUCKET="" PREFIX="" OBJECT="" AT="" AT_TIME="" LIST_RUNS=0 DRY_RUN=0 VERIFY="${VERIFY:-manifest}"
while [ $# -gt 0 ]; do
  case "$1" in
    --bucket) BUCKET="${2:?}"; shift ;;
    --prefix) PREFIX="${2:?}"; shift ;;
    --object) OBJECT="${2:?}"; shift ;;
    --at) AT="${2:?}"; shift ;;
    --at-time) AT_TIME="${2:?}"; shift ;;
    --list-runs) LIST_RUNS=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --verify) VERIFY="${2:?}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument $1" ;;
  esac
  shift
done
[ -n "$BUCKET" ] || die "--bucket is required"
case "$VERIFY" in manifest|full|none) ;; *) die "--verify must be manifest, full or none" ;; esac
[ -z "$OBJECT" ] || [ -z "$PREFIX" ] || die "use --object or --prefix, not both"
[ -z "$AT" ] || [ -z "$AT_TIME" ] || die "use --at or --at-time, not both"
[ -z "$OBJECT" ] || { [ -z "$AT" ] && [ -z "$AT_TIME" ]; } || die "--object with a point in time is not supported; use --prefix with the exact key"

TRANSFERS="${TRANSFERS:-16}"
CHECKERS="${CHECKERS:-32}"
INTO_BUCKET="${INTO_BUCKET:-$BUCKET}"
RESTORE_LOCKS="${RESTORE_LOCKS:-auto}"
WORK_DIR="${WORK_DIR:-$PWD/work}"
export WORK_DIR
RESTORE_ID="${RESTORE_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
LOG_DIR="$WORK_DIR/restore-logs/$RESTORE_ID"
CLOGS="/work/restore-logs/$RESTORE_ID"
mkdir -p "$LOG_DIR"

side_setup from FROM true
[ "$LIST_RUNS" = 1 ] || side_setup to TO false

COMMON_FLAGS=(--transfers "$TRANSFERS" --checkers "$CHECKERS" --retries 3 --low-level-retries 10 --fast-list)
dry=()
[ "$DRY_RUN" = 1 ] && dry=(--dry-run)

runs() { rclone_run lsf "$(repo_inventory_runs from)" --dirs-only 2>/dev/null | sed 's:/$::' | sort; }
# Runs that recorded this bucket (an inventory key list exists).
bucket_runs() {
  local r
  for r in $(runs); do
    if [ -n "$(rclone_run lsf "$(repo_inventory from "$r" "$BUCKET" lst)" 2>/dev/null)" ]; then echo "$r"; fi
  done
}
fetch() { # RUN EXT -> $LOG_DIR/inv.EXT ; returns non-zero if missing
  rm -f "$LOG_DIR/inv.$2"
  rclone_run copyto "$(repo_inventory from "$1" "$BUCKET" "$2")" "$CLOGS/inv.$2" -q >/dev/null 2>&1 && [ -f "$LOG_DIR/inv.$2" ]
}

if [ "$LIST_RUNS" = 1 ]; then
  echo "runs recorded for $BUCKET (oldest first), with end time and archive mode:"
  for r in $(bucket_runs); do
    if fetch "$r" endtime; then printf '%s  %s\n' "$r" "$(tr '\n' ' ' < "$LOG_DIR/inv.endtime")"; else echo "$r"; fi
  done
  exit 0
fi

# Which run describes the state we are restoring?
RUN=""
if [ -n "$AT" ]; then
  RUN="$AT"
elif [ -n "$AT_TIME" ]; then
  for r in $(bucket_runs); do
    if fetch "$r" endtime; then
      t="$(head -1 "$LOG_DIR/inv.endtime")"
      if [[ "$t" < "$AT_TIME" || "$t" == "$AT_TIME" ]]; then RUN="$r"; fi
    fi
  done
  [ -n "$RUN" ] || die "no run of $BUCKET ended at or before $AT_TIME"
else
  RUN="$(bucket_runs | tail -1)"
fi
[ -n "$RUN" ] || die "the repository has no recorded run for $BUCKET"
MODE=backup-dir
TIME_AT=""
if fetch "$RUN" endtime; then
  TIME_AT="$(head -1 "$LOG_DIR/inv.endtime")"
  if grep -q '^mode=versioning' "$LOG_DIR/inv.endtime"; then MODE=versioning; fi
fi
[ -z "$AT_TIME" ] || TIME_AT="$AT_TIME"
log "restoring $BUCKET from run $RUN (mode $MODE${TIME_AT:+, as of $TIME_AT UTC})"

# Manifests of that run (hash lists, key list, lock settings).
fetch "$RUN" lst || die "no key list for run $RUN"
have_manifest=1
fetch "$RUN" md5sum || { : > "$LOG_DIR/inv.md5sum"; have_manifest=0; }
fetch "$RUN" sha256sum || : > "$LOG_DIR/inv.sha256sum"
have_locks=0
if fetch "$RUN" locks; then have_locks=1; fi

# Scope of the restore. md5sum lines are "md5(32)  key", sha256sum lines "sha256(64)  key".
filter_keys() { # stdin keys -> stdout keys inside the restore scope
  if [ -n "$OBJECT" ]; then awk -v o="$OBJECT" '$0 == o'
  elif [ -n "$PREFIX" ]; then awk -v p="$PREFIX" 'index($0, p) == 1'
  else cat; fi
}
filter_sums() { # $1 = width of the hash column; stdin sum lines -> stdout lines inside scope
  local off=$(( $1 + 3 ))
  if [ -n "$OBJECT" ]; then awk -v o="$OBJECT" -v off="$off" 'substr($0, off) == o'
  elif [ -n "$PREFIX" ]; then awk -v p="$PREFIX" -v off="$off" 'index(substr($0, off), p) == 1'
  else cat; fi
}

dest="to:$INTO_BUCKET"
cur="$(repo_current from "$BUCKET")"
t0="$(now_s)"
rc=0

if [ "$DRY_RUN" = 0 ]; then
  if [ "$have_locks" = 1 ] && [ "$RESTORE_LOCKS" != 0 ]; then
    S3_ENDPOINT="$TO_ENDPOINT" S3_ACCESS_KEY="$TO_ACCESS_KEY" S3_SECRET_KEY="$TO_SECRET_KEY" py_run mb "$INTO_BUCKET" --lock >/dev/null \
      || die "cannot create the destination bucket with object lock"
  fi
  # rclone copy with --files-from-raw does not create a missing destination bucket
  # ("error reading destination root directory: directory not found"), so create it first.
  rclone_run mkdir "$dest" || die "cannot create destination bucket $INTO_BUCKET"
fi

copy_flags=("${COMMON_FLAGS[@]}" --checksum --metadata "${dry[@]}")
if [ -n "$OBJECT" ]; then
  rclone_run copyto "$cur/$OBJECT" "$dest/$OBJECT" "${copy_flags[@]}" -v --use-json-log --stats 1h --log-file "$CLOGS/restore.log" || rc=$?
elif [ -z "$AT" ] && [ -z "$AT_TIME" ]; then
  rclone_run copy "$cur${PREFIX:+/$PREFIX}" "$dest${PREFIX:+/$PREFIX}" "${copy_flags[@]}" -v --use-json-log --stats 1h --log-file "$CLOGS/restore.log" || rc=$?
elif [ "$MODE" = versioning ]; then
  at_remote fromat from "$TIME_AT"
  atpath="${cur/from:/fromat:}"
  rclone_run copy "$atpath${PREFIX:+/$PREFIX}" "$dest${PREFIX:+/$PREFIX}" "${copy_flags[@]}" -v --use-json-log --stats 1h --log-file "$CLOGS/restore.log" || rc=$?
else
  # backup-dir: the current copy limited to the keys that existed, then the archive areas of later runs, newest first
  filter_keys < "$LOG_DIR/inv.lst" > "$LOG_DIR/scope.lst"
  rclone_run copy "$cur" "$dest" "${copy_flags[@]}" --files-from-raw "$CLOGS/scope.lst" -v --use-json-log --stats 1h --log-file "$CLOGS/restore-current.log" || rc=$?
  mapfile -t later < <(rclone_run lsf "$(repo_archives from "$BUCKET")" --dirs-only 2>/dev/null | sed 's:/$::' | awk -v at="$RUN" '$0 > at' | sort -r)
  for r in "${later[@]}"; do
    [ -n "$r" ] || continue
    log "overlay archive of run $r"
    rclone_run copy "$(repo_archive from "$BUCKET" "$r")" "$dest" "${copy_flags[@]}" --files-from-raw "$CLOGS/scope.lst" \
      -v --use-json-log --stats 1h --log-file "$CLOGS/restore-$r.log" || rc=$?
  done
fi
log "copy phase finished in $(elapsed_since "$t0")s wall, rclone exit $rc"
[ "$rc" -eq 0 ] || exit 2
[ "$DRY_RUN" = 0 ] || exit 0

# Object lock: re-apply retention and legal hold to the restored current versions.
if [ "$have_locks" = 1 ] && [ "$RESTORE_LOCKS" != 0 ]; then
  S3_ENDPOINT="$TO_ENDPOINT" S3_ACCESS_KEY="$TO_ACCESS_KEY" S3_SECRET_KEY="$TO_SECRET_KEY" \
    py_run lock-import --bucket "$INTO_BUCKET" --in "$CLOGS/inv.locks" | tee "$LOG_DIR/locks-applied.json" >&2 || { log "lock re-apply reported failures"; exit 2; }
fi

# Verify against the manifest of the run, not against ETags of the backup copy.
if [ "$VERIFY" = none ]; then exit 0; fi
if [ "$have_manifest" = 0 ]; then log "ERROR: run $RUN has no hash manifest; rerun with --verify none to skip"; exit 4; fi
t1="$(now_s)"
filter_sums 32 < "$LOG_DIR/inv.md5sum" > "$LOG_DIR/v.md5sum"
filter_sums 64 < "$LOG_DIR/inv.sha256sum" > "$LOG_DIR/v.sha256sum"
sed 's/^.\{66\}//' "$LOG_DIR/v.sha256sum" > "$LOG_DIR/v.nohash"
sed 's/^.\{34\}//' "$LOG_DIR/v.md5sum" > "$LOG_DIR/v.md5keys"
VERIFY_TOOL_ERROR=0
compare_md5_listing "$dest" "$LOG_DIR/v.md5sum" "$LOG_DIR/v.bad.md5"
verify_sha256 "$dest" "v.sha256sum" "v.nohash" "$LOG_DIR/v.bad.sha"
if [ "$VERIFY" = full ]; then
  verify_md5_download "$dest" "v.md5sum" "v.md5keys" "$LOG_DIR/v.bad.md5dl"
else
  : > "$LOG_DIR/v.bad.md5dl"
fi
sort -u "$LOG_DIR/v.bad.md5" "$LOG_DIR/v.bad.sha" "$LOG_DIR/v.bad.md5dl" > "$LOG_DIR/v.bad"
nbad="$(grep -c '' "$LOG_DIR/v.bad" || true)"
nmd5="$(grep -c '' "$LOG_DIR/v.md5sum" || true)"
nsha="$(grep -c '' "$LOG_DIR/v.sha256sum" || true)"
nchecked=$(( nmd5 + nsha ))
log "manifest verification ($VERIFY): $nchecked object(s) checked, $nbad mismatch(es), $(elapsed_since "$t1")s"
if [ "$VERIFY_TOOL_ERROR" = 1 ]; then log "VERIFICATION COULD NOT RUN (rclone failed or did not confirm every key), see $LOG_DIR/v.bad*"; exit 5; fi
if [ "$nbad" -gt 0 ]; then log "MISMATCH, see $LOG_DIR/v.bad"; exit 4; fi
