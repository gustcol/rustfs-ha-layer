#!/usr/bin/env bash
# Back up RustFS (or any S3-compatible) buckets with rclone.
#
# One run, per bucket, in these phases. Nothing is deleted before the copy is verified.
#   0 guard    List what the backup copy holds that the source no longer has. Abort before changing
#              anything when that exceeds MAX_DELETE_COUNT or MAX_DELETE_PERCENT of the copy.
#   1 copy     rclone copy source -> backup copy (never deletes). Replaced objects are kept: as
#              versions (ARCHIVE_MODE=versioning) or moved to an archive area (backup-dir).
#   2 verify   Record hashes of the SOURCE at copy time (MD5 from the listing, SHA-256 by download
#              for objects without a usable MD5, e.g. multipart uploads) and check the copy against
#              them. Mismatches are re-copied once (REPAIR=1) and checked again.
#   3 delete   Only now remove the objects that disappeared from the source: delete markers
#              (versioning) or a move into the archive area (backup-dir).
#   4 record   Key list, hash manifests, object-lock settings and the end time go into the repository.
#   5 check    Optional rclone check (--verify rclone-hash or rclone-download).
#
# Exit codes: 0 ok, 1 usage or configuration, 2 rclone or reachability failure,
#             3 delete guard tripped, 4 verification found a mismatch that repair did not fix,
#             5 verification could not run (rclone failed or did not confirm every key).
#
# Source (always S3):  SRC_ENDPOINT SRC_ACCESS_KEY SRC_SECRET_KEY
# Repository:          DST_TYPE=s3|local, then DST_ENDPOINT/DST_ACCESS_KEY/DST_SECRET_KEY or DST_LOCAL_DIR
# Optional: BUCKETS (comma list or "all"), ARCHIVE_BUCKET, RUN_ID, ARCHIVE_MODE (auto|versioning|backup-dir;
#   auto = versioning for an S3 repository, backup-dir for a directory), MAX_DELETE_COUNT (1000),
#   MAX_DELETE_PERCENT (10), ALLOW_MASS_DELETE (0), REPAIR (1), TRANSFERS (16), CHECKERS (32),
#   FAST_LIST (1), PRESERVE_METADATA (1), RECORD_LOCKS (auto|0|1), ALLOW_NO_XATTR (0),
#   COUNT_REQUESTS (0), WORK_DIR, DOCKER_NETWORK.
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
  cat <<'USAGE'

Usage: backup.sh [--dry-run] [--verify manifest|full|rclone-hash|rclone-download|none] [--buckets a,b|all] [--help]
  manifest         (default) compare the copy with the recorded hashes; reads only objects without MD5
  full             as manifest, but reads every object of the copy and hashes it
USAGE
}

DRY_RUN=0
VERIFY="${VERIFY:-manifest}"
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
case "$VERIFY" in manifest|full|rclone-hash|rclone-download|none) ;; *) die "bad --verify value $VERIFY" ;; esac

RUN_ID="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
MAX_DELETE_COUNT="${MAX_DELETE_COUNT:-1000}"
MAX_DELETE_PERCENT="${MAX_DELETE_PERCENT:-10}"
ALLOW_MASS_DELETE="${ALLOW_MASS_DELETE:-0}"
REPAIR="${REPAIR:-1}"
TRANSFERS="${TRANSFERS:-16}"
CHECKERS="${CHECKERS:-32}"
FAST_LIST="${FAST_LIST:-1}"
PRESERVE_METADATA="${PRESERVE_METADATA:-1}"
RECORD_LOCKS="${RECORD_LOCKS:-auto}"
ALLOW_NO_XATTR="${ALLOW_NO_XATTR:-0}"
COUNT_REQUESTS="${COUNT_REQUESTS:-0}"
ARCHIVE_MODE="${ARCHIVE_MODE:-auto}"
WORK_DIR="${WORK_DIR:-$PWD/work}"
LOG_DIR="$WORK_DIR/backup-logs/$RUN_ID"
CLOGS="/work/backup-logs/$RUN_ID"   # the same directory as seen from inside the tool containers
export WORK_DIR

side_setup src SRC true
side_setup dst DST false
mkdir -p "$LOG_DIR"

if [ "$ARCHIVE_MODE" = auto ]; then
  if [ "$(side_type dst)" = s3 ]; then ARCHIVE_MODE=versioning; else ARCHIVE_MODE=backup-dir; fi
fi
case "$ARCHIVE_MODE" in
  versioning) [ "$(side_type dst)" = s3 ] || die "ARCHIVE_MODE=versioning needs an S3 repository" ;;
  backup-dir) ;;
  *) die "bad ARCHIVE_MODE $ARCHIVE_MODE" ;;
esac

# Flags shared by every rclone call. --checksum is added only where it applies.
COMMON_FLAGS=(--transfers "$TRANSFERS" --checkers "$CHECKERS" --retries 3 --low-level-retries 10)
[ "$FAST_LIST" = 1 ] && COMMON_FLAGS+=(--fast-list)
meta=()
[ "$PRESERVE_METADATA" = 1 ] && meta=(--metadata)
dump=()
[ "$COUNT_REQUESTS" = 1 ] && dump=(--dump headers)
dry=()
[ "$DRY_RUN" = 1 ] && dry=(--dry-run)

# A plain directory keeps content-type and user metadata only as extended attributes.
if [ "$(side_type dst)" = local ] && [ "$PRESERVE_METADATA" = 1 ]; then
  if ! PY_EXTRA_DOCKER_ARGS="-v $DST_LOCAL_DIR:/probe" py_run xattr-probe /probe >"$LOG_DIR/xattr-probe.txt" 2>&1; then
    if [ "$ALLOW_NO_XATTR" = 1 ]; then
      log "WARNING: $DST_LOCAL_DIR does not support user extended attributes; content-type and user metadata will NOT be kept"
      meta=()
    else
      log "ERROR: the directory $DST_LOCAL_DIR does not support user extended attributes, so content-type and user metadata would be lost. Use a filesystem with xattr support, or set ALLOW_NO_XATTR=1 to back up object bytes only."
      exit 1
    fi
  fi
fi

if [ "$BUCKETS" = all ]; then
  list_rc=0
  BUCKET_LIST="$(rclone_run lsf src: --dirs-only 2>"$LOG_DIR/list-buckets.err" | sed 's:/$::')" || list_rc=$?
  if [ "$list_rc" -ne 0 ]; then
    log "ERROR: cannot list source buckets: $(tail -3 "$LOG_DIR/list-buckets.err" | tr '\n' ' ' | cut -c1-300)"
    exit 2
  fi
else
  BUCKET_LIST="$(printf '%s' "$BUCKETS" | tr ',' '\n')"
fi
[ -n "$BUCKET_LIST" ] || die "no buckets to back up"

# Fail fast when either side is unreachable. Exit 3 from rclone (not found) still proves the server answered.
probe() {
  local rc=0
  rclone_run lsd "$1" --retries 1 --low-level-retries 1 --contimeout 10s --timeout 30s -q >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then log "ERROR: $2 is not reachable or refuses the credentials (rclone exit $rc)"; exit 2; fi
}
mapfile -t bucket_array <<<"$BUCKET_LIST"
probe "src:${bucket_array[0]}" "source"
if [ "$(side_type dst)" = s3 ]; then probe "dst:" "backup repository"; else probe "dst:/mnt/dst" "backup repository"; fi

overall=0
summary="$LOG_DIR/summary.tsv"
printf 'run\tbucket\tguard_s\tcopy_s\tcopy_rclone_s\tverify_s\tdelete_s\ttotal_s\tbytes\ttransfers\tchecks\tdeleted\trepaired\tstatus\n' >> "$summary"
log "run $RUN_ID: archive mode $ARCHIVE_MODE, verify $VERIFY, dry-run $DRY_RUN"

# Keep the most severe exit code seen (5 > 4 > 3 > 2).
set_fail() { if [ "$1" -gt "$overall" ]; then overall="$1"; fi; }

for b in "${bucket_array[@]}"; do
  [ -n "$b" ] || continue
  src="src:$b"
  cur="$(repo_current dst "$b")"
  arc="$(repo_archive dst "$b" "$RUN_ID")"
  t_total="$(now_s)"
  guard_s=0 copy_s=0 copy_r=0 verify_s=0 delete_s=0 bytes=0 transfers=0 checks=0 deleted=0 repaired=0 status=ok
  log "bucket $b: start"

  row() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$RUN_ID" "$b" "$guard_s" "$copy_s" "$copy_r" \
      "$verify_s" "$delete_s" "$(elapsed_since "$t_total")" "$bytes" "$transfers" "$checks" "$deleted" "$repaired" "$status" >> "$summary"
  }

  if [ "$DRY_RUN" = 0 ]; then
    if ! rclone_run mkdir "$cur" >/dev/null 2>&1; then log "bucket $b: cannot create $cur"; status=mkdir-failed; row; set_fail 2; continue; fi
    if [ "$ARCHIVE_MODE" = versioning ]; then
      if ! rclone_run backend versioning "$cur" Enabled >/dev/null 2>&1; then
        log "bucket $b: cannot enable versioning on the copy"; status=versioning-failed; row; set_fail 2; continue
      fi
    fi
  fi

  # Phase 0: guard. The keys the copy has but the source lacks are also the delete list for phase 3.
  t0="$(now_s)"
  rm -f "$LOG_DIR/$b.guard" "$LOG_DIR/$b.dellist"
  rclone_run check "$cur" "$src" --size-only --one-way "${COMMON_FLAGS[@]}" --combined "$CLOGS/$b.guard" -q >/dev/null 2>&1 || true
  would_delete=0 total=0
  if [ -f "$LOG_DIR/$b.guard" ]; then
    sed -n 's/^+ //p' "$LOG_DIR/$b.guard" > "$LOG_DIR/$b.dellist"
    would_delete="$(grep -c '' "$LOG_DIR/$b.dellist" || true)"
    total="$(grep -c '' "$LOG_DIR/$b.guard" || true)"
  else
    : > "$LOG_DIR/$b.dellist"
  fi
  pct=0
  [ "$total" -gt 0 ] && pct=$(( would_delete * 100 / total ))
  guard_s="$(elapsed_since "$t0")"
  log "bucket $b: $would_delete of $total objects in the copy are gone from the source (${pct}%)"
  if [ "$ALLOW_MASS_DELETE" != 1 ] && { [ "$would_delete" -gt "$MAX_DELETE_COUNT" ] || [ "$pct" -gt "$MAX_DELETE_PERCENT" ]; }; then
    log "bucket $b: GUARD TRIPPED (limits: $MAX_DELETE_COUNT objects, ${MAX_DELETE_PERCENT}%). Nothing was changed. Set ALLOW_MASS_DELETE=1 after checking the source."
    status=guard; row; set_fail 3; continue
  fi

  # Phase 1: copy. Never deletes.
  t0="$(now_s)"
  rc=0
  backup_dir=()
  [ "$ARCHIVE_MODE" = backup-dir ] && backup_dir=(--backup-dir "$arc")
  rclone_run copy "$src" "$cur" "${COMMON_FLAGS[@]}" --checksum "${meta[@]}" "${dry[@]}" "${dump[@]}" "${backup_dir[@]}" \
    -v --use-json-log --stats 1h --log-file "$CLOGS/$b.copy.log" || rc=$?
  copy_s="$(elapsed_since "$t0")"
  slog="$LOG_DIR/$b.copy.log"
  copy_r="$(stat_num "$slog" elapsedTime)"; bytes="$(stat_num "$slog" bytes)"
  transfers="$(stat_num "$slog" transfers)"; checks="$(stat_num "$slog" checks)"
  if [ "$COUNT_REQUESTS" = 1 ]; then
    grep -oE '"msg":"(GET|PUT|POST|DELETE|HEAD) [^ ]+ HTTP/1\.1' "$slog" | awk -F'"' '{split($4,a," "); c[a[1]]++; t++} END {for (m in c) printf "%s %d\n", m, c[m]; printf "TOTAL %d\n", t}' | sort > "$LOG_DIR/$b.requests.txt" || true
  fi
  if [ "$rc" -ne 0 ]; then
    log "bucket $b: copy failed with rclone exit $rc, nothing was deleted (see $slog)"
    status="copy-exit-$rc"; row; set_fail 2; continue
  fi
  if [ "$DRY_RUN" = 1 ]; then
    log "bucket $b: dry-run, $would_delete deletion(s) would follow"
    status="dry-run"; row; continue
  fi

  # Phase 2: verify the copy against hashes recorded from the source.
  t0="$(now_s)"
  prev="$(rclone_run lsf "$(repo_inventory_runs dst)" --dirs-only 2>/dev/null | sed 's:/$::' | sort | tail -1 || true)"
  if ! build_manifest "$b" "$src" "$cur" "$prev"; then
    log "bucket $b: could not build the hash manifest"; status=manifest-failed; row; set_fail 2; continue
  fi
  check_copy() { # leaves the keys that do not match in $LOG_DIR/$b.bad
    VERIFY_TOOL_ERROR=0
    compare_md5_listing "$cur" "$LOG_DIR/$b.md5sum" "$LOG_DIR/$b.bad.md5"
    verify_sha256 "$cur" "$b.sha256sum" "$b.nohash" "$LOG_DIR/$b.bad.sha"
    if [ "$VERIFY" = full ]; then
      verify_md5_download "$cur" "$b.md5sum" "$b.md5keys" "$LOG_DIR/$b.bad.md5dl"
    else
      : > "$LOG_DIR/$b.bad.md5dl"
    fi
    sort -u "$LOG_DIR/$b.bad.md5" "$LOG_DIR/$b.bad.sha" "$LOG_DIR/$b.bad.md5dl" > "$LOG_DIR/$b.bad"
  }
  case "$VERIFY" in
    none|rclone-hash|rclone-download) : > "$LOG_DIR/$b.bad" ;;
    *)
      check_copy
      nbad="$(grep -c '' "$LOG_DIR/$b.bad" || true)"
      if [ "$VERIFY_TOOL_ERROR" = 1 ]; then
        log "bucket $b: VERIFICATION COULD NOT RUN (rclone failed or did not confirm every key), see $LOG_DIR/$b.bad*. Deletions are skipped for this bucket."
        verify_s="$(elapsed_since "$t0")"; status=verify-error; row; set_fail 5; continue
      fi
      if [ "$nbad" -gt 0 ]; then
        log "bucket $b: $nbad object(s) in the copy do not match the recorded hashes"
        if [ "$REPAIR" = 1 ]; then
          rclone_run copy "$src" "$cur" "${COMMON_FLAGS[@]}" --checksum --ignore-times "${meta[@]}" "${backup_dir[@]}" \
            --files-from-raw "$CLOGS/$b.bad" -q >/dev/null 2>&1 || true
          repaired="$nbad"
          check_copy
          nbad="$(grep -c '' "$LOG_DIR/$b.bad" || true)"
          if [ "$VERIFY_TOOL_ERROR" = 1 ]; then
            log "bucket $b: VERIFICATION COULD NOT RUN after repair, see $LOG_DIR/$b.bad*. Deletions are skipped for this bucket."
            verify_s="$(elapsed_since "$t0")"; status=verify-error; row; set_fail 5; continue
          fi
        fi
        if [ "$nbad" -gt 0 ]; then
          log "bucket $b: VERIFICATION MISMATCH for $nbad object(s), see $LOG_DIR/$b.bad. Deletions are skipped for this bucket."
          verify_s="$(elapsed_since "$t0")"; status=verify-mismatch; row; set_fail 4; continue
        fi
        log "bucket $b: $repaired object(s) repaired and re-verified"
      fi
      ;;
  esac
  verify_s="$(elapsed_since "$t0")"

  # Phase 3: deletions, only after the copy verified.
  t0="$(now_s)"
  if [ "$would_delete" -gt 0 ]; then
    drc=0
    if [ "$ARCHIVE_MODE" = versioning ]; then
      rclone_run delete "$cur" --files-from-raw "$CLOGS/$b.dellist" --transfers "$TRANSFERS" -q >/dev/null 2>&1 || drc=$?
    else
      rclone_run move "$cur" "$arc" --files-from-raw "$CLOGS/$b.dellist" --transfers "$TRANSFERS" -q >/dev/null 2>&1 || drc=$?
    fi
    if [ "$drc" -ne 0 ]; then
      log "bucket $b: deletion phase failed (rclone exit $drc); no data was lost, the next run repeats it"
      status="delete-exit-$drc"; set_fail 2
    else
      deleted="$would_delete"
    fi
  fi
  delete_s="$(elapsed_since "$t0")"

  # Phase 4: record the state of this run in the repository.
  sleep 1
  { date -u '+%Y-%m-%d %H:%M:%S'; echo "mode=$ARCHIVE_MODE"; } > "$LOG_DIR/$b.endtime"
  rclone_run lsf "$cur" -R --files-only "${COMMON_FLAGS[@]}" > "$LOG_DIR/$b.lst" || true
  if [ "$RECORD_LOCKS" != 0 ]; then
    rm -f "$LOG_DIR/$b.locks"
    if ! S3_ENDPOINT="$SRC_ENDPOINT" S3_ACCESS_KEY="$SRC_ACCESS_KEY" S3_SECRET_KEY="$SRC_SECRET_KEY" \
        py_run lock-export --bucket "$b" --out "$CLOGS/$b.locks" > "$LOG_DIR/$b.locks.out" 2>&1; then
      log "bucket $b: could not read object-lock settings ($(tail -1 "$LOG_DIR/$b.locks.out" | cut -c1-120))"
      if [ "$RECORD_LOCKS" = 1 ]; then status=locks-failed; set_fail 2; fi
    fi
  fi
  for ext in lst md5sum sha256sum meta locks endtime; do
    [ -f "$LOG_DIR/$b.$ext" ] || continue
    if ! rclone_run copyto "$CLOGS/$b.$ext" "$(repo_inventory dst "$RUN_ID" "$b" "$ext")" -q >/dev/null 2>&1; then
      log "bucket $b: could not store $ext in the repository"; status=record-failed; set_fail 2
    fi
  done

  # Phase 5: optional rclone check.
  if [ "$VERIFY" = rclone-hash ] || [ "$VERIFY" = rclone-download ]; then
    vflags=("${COMMON_FLAGS[@]}")
    [ "$VERIFY" = rclone-download ] && vflags+=(--download)
    vrc=0
    rclone_run check "$src" "$cur" "${vflags[@]}" --combined "$CLOGS/$b.check" -q >"$LOG_DIR/$b.check.out" 2>&1 || vrc=$?
    diffs="$(grep -c '^[-+*!] ' "$LOG_DIR/$b.check" || true)"
    log "bucket $b: rclone check ($VERIFY) exit=$vrc, differences=$diffs"
    if [ "$vrc" -ne 0 ] || [ "$diffs" -ne 0 ]; then status=check-mismatch; set_fail 4; fi
  fi
  row
done

log "run $RUN_ID finished with exit $overall, summary: $summary"
cat "$summary" >&2
exit "$overall"
