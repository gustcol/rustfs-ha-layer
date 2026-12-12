#!/usr/bin/env bash
# Periodic verification of the backup repository against its own hash manifests. It needs no
# access to the source. Run it from cron or a timer (see docs/BACKUP-RESTORE.md).
#
#   verify.sh --mode quick   MD5 from a listing for single-part objects, SHA-256 by download for objects
#                            without a usable MD5. Reads only the latter. Does not notice damage that the
#                            server's stored ETag does not reflect.
#   verify.sh --mode full    Reads and hashes every object of the copy and compares with the manifest.
#
# Exit codes: 0 ok, 1 usage, 2 no manifest found, 4 mismatch (keys listed in the report),
#             5 verification could not run (rclone failed or did not confirm every key).
# Repository: FROM_TYPE=s3|local, FROM_ENDPOINT/FROM_ACCESS_KEY/FROM_SECRET_KEY or FROM_LOCAL_DIR.
# Optional: BUCKETS (comma list or all), ARCHIVE_BUCKET, TRANSFERS, WORK_DIR, DOCKER_NETWORK.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"
# shellcheck source=lib/repo.sh
. "$here/lib/repo.sh"
# shellcheck source=lib/manifest.sh
. "$here/lib/manifest.sh"

MODE=quick
BUCKETS="${BUCKETS:-all}"
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE="${2:?}"; shift ;;
    --buckets) BUCKETS="${2:?}"; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
case "$MODE" in quick|full) ;; *) die "--mode must be quick or full" ;; esac

TRANSFERS="${TRANSFERS:-16}"
CHECKERS="${CHECKERS:-32}"
WORK_DIR="${WORK_DIR:-$PWD/work}"
export WORK_DIR
VID="verify-$(date -u +%Y%m%dT%H%M%SZ)"
LOG_DIR="$WORK_DIR/verify-logs/$VID"
CLOGS="/work/verify-logs/$VID"
mkdir -p "$LOG_DIR"
COMMON_FLAGS=(--transfers "$TRANSFERS" --checkers "$CHECKERS" --retries 3 --low-level-retries 10 --fast-list)
side_setup from FROM true

# An unreachable repository is "verification could not run", never a pass.
probe_rc=0
if [ "$(side_type from)" = s3 ]; then probe_path="from:"; else probe_path="from:/mnt/from"; fi
rclone_run lsd "$probe_path" --retries 1 --low-level-retries 1 --contimeout 10s --timeout 30s -q >/dev/null 2>"$LOG_DIR/probe.err" || probe_rc=$?
if [ "$probe_rc" -ne 0 ] && [ "$probe_rc" -ne 3 ]; then
  log "ERROR: the repository is not reachable or refuses the credentials (rclone exit $probe_rc), see $LOG_DIR/probe.err"
  exit 5
fi

if [ "$BUCKETS" = all ]; then
  if [ "$(side_type from)" = s3 ]; then
    BUCKET_LIST="$(rclone_run lsf from: --dirs-only | sed 's:/$::' | grep -vx "$ARCHIVE_BUCKET" || true)"
  else
    BUCKET_LIST="$(rclone_run lsf "from:/mnt/from/current" --dirs-only | sed 's:/$::')"
  fi
else
  BUCKET_LIST="$(printf '%s' "$BUCKETS" | tr ',' '\n')"
fi
mapfile -t bucket_array <<<"$BUCKET_LIST"

overall=0
printf 'bucket\trun\tmode\tmd5_objects\tsha256_objects\tmismatches\tseconds\n' > "$LOG_DIR/report.tsv"
for b in "${bucket_array[@]}"; do
  [ -n "$b" ] || continue
  t0="$(now_s)"
  run="$(rclone_run lsf "$(repo_inventory_runs from)" --dirs-only 2>/dev/null | sed 's:/$::' | sort | while read -r r; do
           if [ -n "$(rclone_run lsf "$(repo_inventory from "$r" "$b" md5sum)" 2>/dev/null)" ]; then echo "$r"; fi; done | tail -1)"
  if [ -z "$run" ]; then log "bucket $b: no manifest in the repository"; overall=2; continue; fi
  for ext in md5sum sha256sum; do
    rm -f "$LOG_DIR/$b.$ext"
    rclone_run copyto "$(repo_inventory from "$run" "$b" "$ext")" "$CLOGS/$b.$ext" -q >/dev/null 2>&1 || : > "$LOG_DIR/$b.$ext"
  done
  sed 's/^.\{66\}//' "$LOG_DIR/$b.sha256sum" > "$LOG_DIR/$b.nohash"
  sed 's/^.\{34\}//' "$LOG_DIR/$b.md5sum" > "$LOG_DIR/$b.md5keys"
  cur="$(repo_current from "$b")"
  VERIFY_TOOL_ERROR=0
  if [ "$MODE" = full ]; then
    verify_md5_download "$cur" "$b.md5sum" "$b.md5keys" "$LOG_DIR/$b.bad.md5"
  else
    compare_md5_listing "$cur" "$LOG_DIR/$b.md5sum" "$LOG_DIR/$b.bad.md5"
  fi
  verify_sha256 "$cur" "$b.sha256sum" "$b.nohash" "$LOG_DIR/$b.bad.sha"
  sort -u "$LOG_DIR/$b.bad.md5" "$LOG_DIR/$b.bad.sha" > "$LOG_DIR/$b.bad"
  nbad="$(grep -c '' "$LOG_DIR/$b.bad" || true)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$b" "$run" "$MODE" "$(grep -c '' "$LOG_DIR/$b.md5sum" || true)" "$(grep -c '' "$LOG_DIR/$b.sha256sum" || true)" "$nbad" "$(elapsed_since "$t0")" >> "$LOG_DIR/report.tsv"
  if [ "$VERIFY_TOOL_ERROR" = 1 ]; then
    log "bucket $b: VERIFICATION COULD NOT RUN (rclone failed or did not confirm every key), see $LOG_DIR/$b.bad*"; overall=5
  elif [ "$nbad" -gt 0 ]; then
    log "bucket $b: $nbad object(s) do not match the manifest of run $run, see $LOG_DIR/$b.bad"; [ "$overall" -ge 4 ] || overall=4
  fi
done
cat "$LOG_DIR/report.tsv" >&2
exit "$overall"
