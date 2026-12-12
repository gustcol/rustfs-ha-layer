#!/usr/bin/env bash
# Backup repository layout and endpoint setup, shared by backup.sh and restore.sh.
# shellcheck shell=bash
#
# A "side" is described by environment variables with a common prefix P:
#   P_TYPE        s3 (default) or local
#   P_ENDPOINT    s3: http(s)://host:port
#   P_ACCESS_KEY  s3: access key
#   P_SECRET_KEY  s3: secret key
#   P_LOCAL_DIR   local: absolute host directory (no spaces)
#
# Layout of a repository (the backup target):
#   s3:     <bucket>                                 current copy of each source bucket
#           <ARCHIVE_BUCKET>/<bucket>/<run-id>/...   objects replaced or deleted by that run
#           <ARCHIVE_BUCKET>/_inventory/<run-id>/<bucket>.lst   key list of <bucket> after the run
#   local:  <dir>/current/<bucket>/...  <dir>/archive/<bucket>/<run-id>/...  <dir>/inventory/<run-id>/<bucket>.lst

ARCHIVE_BUCKET="${ARCHIVE_BUCKET:-rustfs-backup-archive}"

# side_setup NAME PREFIX [NO_CHECK_BUCKET]: defines rclone remote NAME from PREFIX_* variables.
side_setup() {
  local name="$1" p="$2" nocheck="${3:-true}" type up dir tv ev av sv dv
  tv="${p}_TYPE"; ev="${p}_ENDPOINT"; av="${p}_ACCESS_KEY"; sv="${p}_SECRET_KEY"; dv="${p}_LOCAL_DIR"
  type="${!tv:-s3}"
  up="$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')"
  printf -v "SIDE_TYPE_${up}" '%s' "$type"
  if [ "$type" = "s3" ]; then
    need_var "$ev" "$av" "$sv"
    define_remote "$name" "${!ev}" "${!av}" "${!sv}" "$nocheck"
  elif [ "$type" = "local" ]; then
    need_var "$dv"
    dir="${!dv}"
    case "$dir" in /*) ;; *) die "$dv must be an absolute path" ;; esac
    mkdir -p "$dir"
    export "RCLONE_CONFIG_${up}_TYPE=local"
    RCLONE_EXTRA_DOCKER_ARGS="${RCLONE_EXTRA_DOCKER_ARGS:-} -v $dir:/mnt/$name"
  else
    die "$tv must be s3 or local, got $type"
  fi
}

side_type() {
  local v
  v="SIDE_TYPE_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
  printf '%s' "${!v}"
}

# Paths inside a repository.
repo_current()   { if [ "$(side_type "$1")" = s3 ]; then printf '%s:%s' "$1" "$2"; else printf '%s:/mnt/%s/current/%s' "$1" "$1" "$2"; fi; }
repo_archive()   { if [ "$(side_type "$1")" = s3 ]; then printf '%s:%s/%s/%s' "$1" "$ARCHIVE_BUCKET" "$2" "$3"; else printf '%s:/mnt/%s/archive/%s/%s' "$1" "$1" "$2" "$3"; fi; }
repo_archives()  { if [ "$(side_type "$1")" = s3 ]; then printf '%s:%s/%s' "$1" "$ARCHIVE_BUCKET" "$2"; else printf '%s:/mnt/%s/archive/%s' "$1" "$1" "$2"; fi; }
# Per-run inventory files: <bucket>.lst (keys), .md5sum, .sha256sum, .meta, .locks, plus _endtime.
# repo_inventory SIDE RUN BUCKET EXT  (EXT defaults to lst)
repo_inventory() {
  local ext="${4:-lst}"
  if [ "$(side_type "$1")" = s3 ]; then printf '%s:%s/_inventory/%s/%s.%s' "$1" "$ARCHIVE_BUCKET" "$2" "$3" "$ext"
  else printf '%s:/mnt/%s/inventory/%s/%s.%s' "$1" "$1" "$2" "$3" "$ext"; fi
}
repo_inventory_runs() {
  if [ "$(side_type "$1")" = s3 ]; then printf '%s:%s/_inventory' "$1" "$ARCHIVE_BUCKET"
  else printf '%s:/mnt/%s/inventory' "$1" "$1"; fi
}

# stat_num LOGFILE KEY : numeric field from the last rclone JSON stats line in LOGFILE.
stat_num() {
  local v
  v="$(grep '"stats":{' "$1" | tail -1 | grep -o "\"$2\":[0-9.]*" | head -1 | cut -d: -f2 || true)"
  printf '%s' "${v:-0}"
}
