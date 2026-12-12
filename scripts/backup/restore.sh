#!/usr/bin/env bash
# Restore from a repository written by backup.sh.
#
#   restore.sh --list-runs --bucket B          show archive runs and inventories for B
#   restore.sh --bucket B                      restore the whole bucket (latest backup state)
#   restore.sh --bucket B --prefix tenant-1/   restore one prefix
#   restore.sh --bucket B --object tenant-1/a b.pdf   restore one object
#   restore.sh --bucket B --at RUN_ID          point in time: the state as it was right after run RUN_ID
#
# Restore uses rclone copy, never sync, so it never deletes anything at the destination.
# Point-in-time restore needs the inventory of RUN_ID and the archive areas of every
# later run (backup.sh writes both).
#
# Repository (where the backup lives):  FROM_TYPE=s3|local, FROM_ENDPOINT/FROM_ACCESS_KEY/FROM_SECRET_KEY or FROM_LOCAL_DIR
# Destination (always S3):              TO_ENDPOINT TO_ACCESS_KEY TO_SECRET_KEY
# Optional: ARCHIVE_BUCKET, INTO_BUCKET (restore into a different bucket name), TRANSFERS, CHECKERS, WORK_DIR, DOCKER_NETWORK
#
# Exit codes: 0 ok, 1 usage or configuration, 2 rclone failed, 4 verification mismatch.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"
# shellcheck source=lib/repo.sh
. "$here/lib/repo.sh"

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

BUCKET="" PREFIX="" OBJECT="" AT="" LIST_RUNS=0 DRY_RUN=0 VERIFY="${VERIFY:-hash}"
while [ $# -gt 0 ]; do
  case "$1" in
    --bucket) BUCKET="${2:?}"; shift ;;
    --prefix) PREFIX="${2:?}"; shift ;;
    --object) OBJECT="${2:?}"; shift ;;
    --at) AT="${2:?}"; shift ;;
    --list-runs) LIST_RUNS=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --verify) VERIFY="${2:?}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument $1" ;;
  esac
  shift
done
[ -n "$BUCKET" ] || die "--bucket is required"
case "$VERIFY" in hash|download|none) ;; *) die "--verify must be hash, download or none" ;; esac
[ -z "$OBJECT" ] || [ -z "$PREFIX" ] || die "use --object or --prefix, not both"
[ -z "$OBJECT" ] || [ -z "$AT" ] || die "--object with --at is not supported; use --prefix with the exact key"

TRANSFERS="${TRANSFERS:-16}"
CHECKERS="${CHECKERS:-32}"
INTO_BUCKET="${INTO_BUCKET:-$BUCKET}"
WORK_DIR="${WORK_DIR:-$PWD/work}"
export WORK_DIR
RESTORE_ID="${RESTORE_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
LOG_DIR="$WORK_DIR/restore-logs/$RESTORE_ID"
mkdir -p "$LOG_DIR"
clogs="/work/restore-logs/$RESTORE_ID"

side_setup from FROM true
if [ "$LIST_RUNS" = 0 ]; then
  side_setup to TO false
fi

flags=(--transfers "$TRANSFERS" --checkers "$CHECKERS" --retries 3 --low-level-retries 10 --fast-list)
dry=()
[ "$DRY_RUN" = 1 ] && dry=(--dry-run)

list_runs() {
  rclone_run lsf "$(repo_archives from "$BUCKET")" --dirs-only 2>/dev/null | sed 's:/$::' | sort || true
}

if [ "$LIST_RUNS" = 1 ]; then
  echo "archive areas (runs that replaced or deleted objects) for $BUCKET:"
  list_runs
  exit 0
fi

dest="to:$INTO_BUCKET"
cur="$(repo_current from "$BUCKET")"
# rclone copy with --files-from-raw does not create a missing destination bucket
# ("error reading destination root directory: directory not found"), so create it first.
if [ "$DRY_RUN" = 0 ]; then
  rclone_run mkdir "$dest" || die "cannot create destination bucket $INTO_BUCKET"
fi
t0="$(now_s)"
rc=0

if [ -n "$OBJECT" ]; then
  log "restore object '$OBJECT' of $BUCKET"
  rclone_run copyto "$cur/$OBJECT" "$dest/$OBJECT" "${flags[@]}" --checksum --metadata "${dry[@]}" \
    -v --use-json-log --stats 1h --log-file "$clogs/restore.log" || rc=$?
elif [ -z "$AT" ]; then
  log "restore ${PREFIX:-whole bucket} of $BUCKET (latest backup state)"
  rclone_run copy "$cur${PREFIX:+/$PREFIX}" "$dest${PREFIX:+/$PREFIX}" "${flags[@]}" --checksum --metadata "${dry[@]}" \
    -v --use-json-log --stats 1h --log-file "$clogs/restore.log" || rc=$?
else
  log "point-in-time restore of $BUCKET as of the end of run $AT"
  inv="$LOG_DIR/inventory.lst"
  rclone_run cat "$(repo_inventory from "$AT" "$BUCKET")" > "$inv" || die "no inventory for run $AT"
  if [ -n "$PREFIX" ]; then
    awk -v p="$PREFIX" 'index($0, p) == 1' "$inv" > "$inv.filtered"
    mv "$inv.filtered" "$inv"
  fi
  log "inventory has $(grep -c '' "$inv") keys"
  # 1) current state, restricted to keys that existed at that time
  rclone_run copy "$cur" "$dest" "${flags[@]}" --checksum --metadata "${dry[@]}" --files-from-raw "$clogs/inventory.lst" \
    -v --use-json-log --stats 1h --log-file "$clogs/restore-current.log" || rc=$?
  # 2) archive areas of later runs, newest first, so the oldest later run wins last
  mapfile -t later < <(list_runs | awk -v at="$AT" '$0 > at' | sort -r)
  for r in "${later[@]}"; do
    [ -n "$r" ] || continue
    log "overlay archive of run $r"
    rclone_run copy "$(repo_archive from "$BUCKET" "$r")" "$dest" "${flags[@]}" --checksum --metadata "${dry[@]}" \
      --files-from-raw "$clogs/inventory.lst" -v --use-json-log --stats 1h --log-file "$clogs/restore-$r.log" || rc=$?
  done
fi
secs="$(elapsed_since "$t0")"
log "restore finished in ${secs}s wall, rclone exit $rc"
[ "$rc" -eq 0 ] || exit 2

if [ "$VERIFY" != none ] && [ "$DRY_RUN" = 0 ]; then
  vrc=0
  if [ -n "$AT" ]; then
    # Key-set check against the inventory (hashes were checked by rclone during each copy).
    rclone_run lsf "$dest${PREFIX:+/$PREFIX}" -R --files-only --fast-list | sort > "$LOG_DIR/restored.lst"
    sort "$LOG_DIR/inventory.lst" > "$LOG_DIR/inventory.sorted"
    if ! diff -q "$LOG_DIR/inventory.sorted" "$LOG_DIR/restored.lst" >/dev/null; then
      log "VERIFY: restored key set differs from the inventory of run $AT"
      vrc=4
    fi
  else
    vflags=(--transfers "$TRANSFERS" --checkers "$CHECKERS" --fast-list --one-way)
    [ "$VERIFY" = download ] && vflags+=(--download)
    src_for_check="$cur${PREFIX:+/$PREFIX}"
    dst_for_check="$dest${PREFIX:+/$PREFIX}"
    if [ -n "$OBJECT" ]; then
      printf '%s\n' "$OBJECT" > "$LOG_DIR/one.lst"
      rclone_run check "$cur" "$dest" "${vflags[@]}" --files-from-raw "$clogs/one.lst" -q 2>"$LOG_DIR/check.err" || vrc=4
    else
      rclone_run check "$src_for_check" "$dst_for_check" "${vflags[@]}" -q 2>"$LOG_DIR/check.err" || vrc=4
    fi
  fi
  if [ "$vrc" -eq 0 ]; then log "verify ($VERIFY): ok"; else log "verify ($VERIFY): MISMATCH, see $LOG_DIR"; fi
  exit "$vrc"
fi
