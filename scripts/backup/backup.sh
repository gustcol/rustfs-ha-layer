#!/usr/bin/env bash
# Back up RustFS (or any S3-compatible) buckets with rclone.
#
# What one run does, per bucket:
#   1. Guard: count what the sync would delete. Abort before changing anything when the
#      count is above MAX_DELETE_COUNT or MAX_DELETE_PERCENT of the backup copy.
#   2. rclone sync SRC:bucket -> backup copy, with --backup-dir so that overwritten and
#      deleted objects are moved to an archive area instead of being lost.
#   3. Record an inventory (key list) of the backup copy after the run.
#   4. Verify with rclone check (hash mode by default, or --download), optional.
#
# Exit codes: 0 ok, 1 usage or configuration, 2 rclone failed, 3 delete guard tripped,
#             4 verification found a mismatch.
#
# Source (always S3):  SRC_ENDPOINT SRC_ACCESS_KEY SRC_SECRET_KEY
# Backup repository:   DST_TYPE=s3|local, then DST_ENDPOINT/DST_ACCESS_KEY/DST_SECRET_KEY or DST_LOCAL_DIR
# Optional: BUCKETS (comma list or "all"), ARCHIVE_BUCKET, RUN_ID, MAX_DELETE_COUNT (1000),
#   MAX_DELETE_PERCENT (10), ALLOW_MASS_DELETE (0), TRANSFERS (16), CHECKERS (32),
#   FAST_LIST (1), PRESERVE_METADATA (1), COUNT_REQUESTS (0), WORK_DIR, DOCKER_NETWORK.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"
# shellcheck source=lib/repo.sh
. "$here/lib/repo.sh"

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
  cat <<'USAGE'

Usage: backup.sh [--dry-run] [--verify hash|download|none] [--buckets a,b|all] [--help]
USAGE
}

DRY_RUN=0
VERIFY="${VERIFY:-hash}"
BUCKETS="${BUCKETS:-all}"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --verify) VERIFY="${2:?--verify needs a value}"; shift ;;
    --buckets) BUCKETS="${2:?--buckets needs a value}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument $1" ;;
  esac
  shift
done
case "$VERIFY" in hash|download|none) ;; *) die "--verify must be hash, download or none" ;; esac

RUN_ID="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
MAX_DELETE_COUNT="${MAX_DELETE_COUNT:-1000}"
MAX_DELETE_PERCENT="${MAX_DELETE_PERCENT:-10}"
ALLOW_MASS_DELETE="${ALLOW_MASS_DELETE:-0}"
TRANSFERS="${TRANSFERS:-16}"
CHECKERS="${CHECKERS:-32}"
FAST_LIST="${FAST_LIST:-1}"
PRESERVE_METADATA="${PRESERVE_METADATA:-1}"
COUNT_REQUESTS="${COUNT_REQUESTS:-0}"
WORK_DIR="${WORK_DIR:-$PWD/work}"
LOG_DIR="${LOG_DIR:-$WORK_DIR/backup-logs/$RUN_ID}"
export WORK_DIR

side_setup src SRC true
side_setup dst DST false
mkdir -p "$LOG_DIR"
container_logs=/work/backup-logs/$RUN_ID   # same directory as LOG_DIR, seen from inside the container
[ "$LOG_DIR" = "$WORK_DIR/backup-logs/$RUN_ID" ] || die "LOG_DIR must be \$WORK_DIR/backup-logs/\$RUN_ID"

# Flags shared by every rclone call. --checksum is added only where it applies (sync).
common=(--transfers "$TRANSFERS" --checkers "$CHECKERS" --retries 3 --low-level-retries 10)
[ "$FAST_LIST" = 1 ] && common+=(--fast-list)
meta=()
[ "$PRESERVE_METADATA" = 1 ] && meta=(--metadata)
dump=()
[ "$COUNT_REQUESTS" = 1 ] && dump=(--dump headers)
dry=()
[ "$DRY_RUN" = 1 ] && dry=(--dry-run)

if [ "$BUCKETS" = all ]; then
  BUCKET_LIST="$(rclone_run lsf src: --dirs-only 2>/dev/null | sed 's:/$::')" || die "cannot list source buckets"
else
  BUCKET_LIST="$(printf '%s' "$BUCKETS" | tr ',' '\n')"
fi
[ -n "$BUCKET_LIST" ] || die "no buckets to back up"

# Fail fast when either side is unreachable. Without this, rclone retries for minutes and the
# delete guard below would read "nothing to compare" as "nothing to delete".
probe() { # remote:path label ; exit 0 and 3 (not found) both prove the server answered
  local rc=0
  rclone_run lsd "$1" --retries 1 --low-level-retries 1 --contimeout 10s --timeout 30s -q >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then log "ERROR: $2 is not reachable or refuses the credentials (rclone exit $rc)"; exit 2; fi
}
mapfile -t bucket_array <<<"$BUCKET_LIST"
probe "src:${bucket_array[0]}" "source"
if [ "$(side_type dst)" = s3 ]; then probe "dst:" "backup repository"; else probe "dst:/mnt/dst" "backup repository"; fi
overall=0
summary="$LOG_DIR/summary.tsv"
printf 'run\tbucket\twall_s\trclone_s\tbytes\ttransfers\tchecks\tdeletes\terrors\tserver_side_copies\tstatus\n' >> "$summary"

for b in "${bucket_array[@]}"; do
  [ -n "$b" ] || continue
  src="src:$b"
  cur="$(repo_current dst "$b")"
  arc="$(repo_archive dst "$b" "$RUN_ID")"
  log "bucket $b: start (run $RUN_ID, dry-run=$DRY_RUN)"

  # 1. Guard. A missing backup copy simply has nothing to delete.
  report="$container_logs/$b.guard"
  rm -f "$LOG_DIR/$b.guard"
  rclone_run check "$cur" "$src" --size-only --one-way "${common[@]}" --combined "$report" -q >/dev/null 2>&1 || true
  if [ -f "$LOG_DIR/$b.guard" ]; then
    would_delete="$(grep -c '^+ ' "$LOG_DIR/$b.guard" || true)"
    total="$(grep -c '' "$LOG_DIR/$b.guard" || true)"
  else
    would_delete=0; total=0
  fi
  pct=0
  [ "$total" -gt 0 ] && pct=$(( would_delete * 100 / total ))
  log "bucket $b: guard says $would_delete of $total backup objects are missing on the source (${pct}%)"
  if [ "$ALLOW_MASS_DELETE" != 1 ] && { [ "$would_delete" -gt "$MAX_DELETE_COUNT" ] || [ "$pct" -gt "$MAX_DELETE_PERCENT" ]; }; then
    log "bucket $b: GUARD TRIPPED (limits: $MAX_DELETE_COUNT objects, ${MAX_DELETE_PERCENT}%). Nothing was changed. Set ALLOW_MASS_DELETE=1 after checking the source."
    printf '%s\t%s\t0\t0\t0\t0\t0\t0\t0\t0\tguard\n' "$RUN_ID" "$b" >> "$summary"
    overall=3
    continue
  fi

  # 2. Sync. Replaced and deleted objects go to the archive area of this run.
  t0="$(now_s)"
  rc=0
  rclone_run sync "$src" "$cur" "${common[@]}" --checksum "${meta[@]}" "${dry[@]}" "${dump[@]}" \
    --backup-dir "$arc" --max-delete "$MAX_DELETE_COUNT" \
    -v --use-json-log --stats 1h --log-file "$container_logs/$b.sync.log" || rc=$?
  secs="$(elapsed_since "$t0")"
  slog="$LOG_DIR/$b.sync.log"
  status=ok
  [ "$rc" -eq 0 ] || status="rclone-exit-$rc"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$RUN_ID" "$b" "$secs" "$(stat_num "$slog" elapsedTime)" "$(stat_num "$slog" bytes)" \
    "$(stat_num "$slog" transfers)" "$(stat_num "$slog" checks)" "$(stat_num "$slog" deletes)" \
    "$(stat_num "$slog" errors)" "$(stat_num "$slog" serverSideCopies)" "$status" >> "$summary"
  if [ "$COUNT_REQUESTS" = 1 ]; then
    # The dump log is JSON-wrapped, so count request lines by their text.
    grep -oE '"msg":"(GET|PUT|POST|DELETE|HEAD) [^ ]+ HTTP/1\.1' "$slog" | awk -F'"' '{split($4,a," "); c[a[1]]++; t++} END {for (m in c) printf "%s %d\n", m, c[m]; printf "TOTAL %d\n", t}' | sort > "$LOG_DIR/$b.requests.txt" || true
  fi
  if [ "$rc" -ne 0 ]; then
    log "bucket $b: rclone sync failed with exit $rc (see $slog)"
    overall=2
    continue
  fi

  # 3. Inventory of the backup copy (the state this run produced).
  if [ "$DRY_RUN" = 0 ]; then
    rclone_run lsf "$cur" -R --files-only "${common[@]}" > "$LOG_DIR/$b.lst" || { log "bucket $b: inventory listing failed"; overall=2; continue; }
    rclone_run_in rcat "$(repo_inventory dst "$RUN_ID" "$b")" < "$LOG_DIR/$b.lst" || { log "bucket $b: inventory upload failed"; overall=2; continue; }
  fi

  # 4. Verify.
  if [ "$VERIFY" != none ] && [ "$DRY_RUN" = 0 ]; then
    vflags=("${common[@]}")
    [ "$VERIFY" = download ] && vflags+=(--download)
    vrc=0
    rclone_run check "$src" "$cur" "${vflags[@]}" --combined "$container_logs/$b.check" -q >"$LOG_DIR/$b.check.out" 2>&1 || vrc=$?
    diffs="$(grep -c '^[-+*!] ' "$LOG_DIR/$b.check" || true)"
    log "bucket $b: check ($VERIFY) exit=$vrc, differences=$diffs"
    if [ "$vrc" -ne 0 ] || [ "$diffs" -ne 0 ]; then
      overall=4
      log "bucket $b: VERIFICATION MISMATCH, see $LOG_DIR/$b.check"
    fi
  fi
done

log "run $RUN_ID finished with exit $overall, summary: $summary"
cat "$summary" >&2
exit "$overall"
