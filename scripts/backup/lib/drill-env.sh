#!/usr/bin/env bash
# Environment for the drill step scripts. Source after cd into the drill directory.
# shellcheck shell=bash
here_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$here_lib/common.sh"

DRILL_DIR="${DRILL_DIR:-$PWD}"
[ -f "$DRILL_DIR/.env" ] || die "no .env in $DRILL_DIR, run drill/00-up.sh first"
set -a
# shellcheck disable=SC1091
. "$DRILL_DIR/.env"
set +a

export DOCKER_NETWORK="rustfsha-backup_default"
export WORK_DIR="$DRILL_DIR/work"
export RESULTS="$WORK_DIR/results"
export MANIFESTS="$WORK_DIR/manifests"
mkdir -p "$RESULTS" "$MANIFESTS"

# Endpoints as seen from the tool containers on the compose network.
PRIMARY_URL="http://primary:9000"
TARGET_URL="http://target:9000"
RESTORE_URL="http://restore:9000"
COLD_URL="http://cold:9000"
FS_TARGET="$DRILL_DIR/fs-target"   # plain directory target (host path)

TENANTS="tenant-a,tenant-b,tenant-c,tenant-d"

# use_s3 primary|target|restore|cold : point py_run at one instance with root credentials.
use_s3() {
  case "$1" in
    primary) S3_ENDPOINT="$PRIMARY_URL"; S3_ACCESS_KEY="$PRIMARY_ACCESS_KEY"; S3_SECRET_KEY="$PRIMARY_SECRET_KEY" ;;
    target)  S3_ENDPOINT="$TARGET_URL";  S3_ACCESS_KEY="$TARGET_ACCESS_KEY";  S3_SECRET_KEY="$TARGET_SECRET_KEY" ;;
    restore) S3_ENDPOINT="$RESTORE_URL"; S3_ACCESS_KEY="$RESTORE_ACCESS_KEY"; S3_SECRET_KEY="$RESTORE_SECRET_KEY" ;;
    cold)    S3_ENDPOINT="$COLD_URL";    S3_ACCESS_KEY="$PRIMARY_ACCESS_KEY"; S3_SECRET_KEY="$PRIMARY_SECRET_KEY" ;;
    *) die "unknown instance $1" ;;
  esac
  export S3_ENDPOINT S3_ACCESS_KEY S3_SECRET_KEY
}

# define_root_remotes : rclone remotes src/dst/restore with root keys (drill only).
define_root_remotes() {
  define_remote primary "$PRIMARY_URL" "$PRIMARY_ACCESS_KEY" "$PRIMARY_SECRET_KEY" false
  define_remote target "$TARGET_URL" "$TARGET_ACCESS_KEY" "$TARGET_SECRET_KEY" false
  define_remote restore "$RESTORE_URL" "$RESTORE_ACCESS_KEY" "$RESTORE_SECRET_KEY" false
}

# timed LABEL cmd... : runs cmd, appends "LABEL seconds exit" to results/timings.tsv, returns cmd status.
timed() {
  local label="$1" t0 rc=0
  shift
  t0="$(now_s)"
  "$@" || rc=$?
  printf '%s\t%s\t%s\n' "$label" "$(elapsed_since "$t0")" "$rc" >> "$RESULTS/timings.tsv"
  log "$label: $(tail -1 "$RESULTS/timings.tsv" | cut -f2)s exit=$rc"
  return "$rc"
}

# verify_s3 INSTANCE MANIFEST_SUBDIR LABEL [extra s3lite verify args]
# Independent check (own SigV4 client, list + download + sha256) against a manifest.
verify_s3() {
  local inst="$1" mdir="$2" label="$3" rc=0
  shift 3
  use_s3 "$inst"
  timed "verify-$label" py_run verify --manifest-dir "/work/manifests/$mdir" "$@" > "$RESULTS/verify-$label.json" || rc=$?
  tr ',' '\n' < "$RESULTS/verify-$label.json" | head -8 >&2
  return "$rc"
}

# purge_instance_bucket REMOTE BUCKET : delete all objects and the bucket (own test instances only).
purge_bucket() {
  define_root_remotes
  rclone_run purge "$1:$2" -q >/dev/null 2>&1 || true
}

rc_json_stats() { grep '"stats":{' "$1" | tail -1; }

# rc_timed LABEL rclone-args... : run rclone with a JSON stats log, append wall and rclone-internal seconds
# to results/timings2.tsv (wall includes container start, which is slow on a busy host).
rc_timed() {
  local label="$1" t0 rc=0
  shift
  t0="$(now_s)"
  rm -f "$RESULTS/$label.log"
  rclone_run "$@" -v --use-json-log --stats 1h --log-file "/work/results/$label.log" || rc=$?
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$(elapsed_since "$t0")" "$(stat_num_file "$RESULTS/$label.log" elapsedTime)" \
    "$(stat_num_file "$RESULTS/$label.log" bytes)" "$(stat_num_file "$RESULTS/$label.log" checks)" "$rc" >> "$RESULTS/timings2.tsv"
  return "$rc"
}

stat_num_file() {
  local v
  v="$(grep '"stats":{' "$1" 2>/dev/null | tail -1 | grep -o "\"$2\":[0-9.]*" | head -1 | cut -d: -f2 || true)"
  printf '%s' "${v:-0}"
}

# head_obj INSTANCE BUCKET KEY : HEAD request, prints status and the relevant headers.
head_obj() {
  use_s3 "$1"
  py_run req HEAD "/$2/$3"
}

# at_remote NEW BASE TIME : a copy of the rclone remote BASE that shows object versions as they
# were at TIME. Use it instead of the global --s3-version-at flag: the global flag also applies to
# the destination remote and then every write fails with "can't modify or delete files in
# --s3-version-at mode".
at_remote() {
  local new base up_new up_base v suffix
  up_new="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
  up_base="$(printf '%s' "$2" | tr '[:lower:]' '[:upper:]')"
  while IFS= read -r v; do
    suffix="${v#RCLONE_CONFIG_"${up_base}"_}"
    export "RCLONE_CONFIG_${up_new}_${suffix}=${!v}"
  done < <(compgen -e | grep "^RCLONE_CONFIG_${up_base}_" || true)
  export "RCLONE_CONFIG_${up_new}_VERSION_AT=$3"
}
