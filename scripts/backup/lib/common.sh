#!/usr/bin/env bash
# Shared helpers for the backup/restore scripts. Source this file, do not run it.
# shellcheck shell=bash

# Images are pinned by digest. Override only to test a newer pair deliberately.
RUSTFS_IMAGE="${RUSTFS_IMAGE:-rustfs/rustfs@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}"
RCLONE_IMAGE="${RCLONE_IMAGE:-rclone/rclone@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134}"
PY_IMAGE="${PY_IMAGE:-python@sha256:bc21b0346f531d55bcf3759f1f03df668fa0f0ba6bb1f5fa50f395f9dd680ea7}"

# Docker network the tool containers join. Empty means the default bridge.
DOCKER_NETWORK="${DOCKER_NETWORK:-}"
TOOL_CPUS="${TOOL_CPUS:-4}"
TOOL_MEMORY="${TOOL_MEMORY:-2g}"
# Host directory mounted at /work in tool containers (logs, manifests, reports).
WORK_DIR="${WORK_DIR:-$PWD/work}"
SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

now_s() { date +%s.%N; }
# elapsed_since START -> seconds with 2 decimals
elapsed_since() { awk -v a="$1" -v b="$(now_s)" 'BEGIN{printf "%.2f", b-a}'; }

need_var() {
  local v
  for v in "$@"; do
    [ -n "${!v:-}" ] || die "required variable $v is not set"
  done
}

_net_args() {
  if [ -n "$DOCKER_NETWORK" ]; then printf '%s\n' "--network" "$DOCKER_NETWORK"; fi
}

# rclone_run [-e NAME ...] -- rclone args...
# Runs the pinned rclone image. Remote definitions come from RCLONE_CONFIG_*
# environment variables that are passed by name, so secrets never appear in argv.
rclone_run() { _rclone_exec "" "$@"; }
# Same as rclone_run but passes stdin through (needed for rcat).
rclone_run_in() { _rclone_exec "-i" "$@"; }

_rclone_exec() {
  local stdin_flag="$1" envs=() net=() extra=() n
  shift
  read -r -a extra <<<"${RCLONE_EXTRA_DOCKER_ARGS:-}"
  while IFS= read -r n; do envs+=("-e" "$n"); done < <(compgen -e | grep '^RCLONE_CONFIG_' || true)
  while IFS= read -r n; do net+=("$n"); done < <(_net_args)
  mkdir -p "$WORK_DIR"
  docker run --rm ${stdin_flag:+"$stdin_flag"} ${RCLONE_NAME:+--name "$RCLONE_NAME"} "${net[@]}" \
    --cpus "$TOOL_CPUS" --memory "$TOOL_MEMORY" \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e RCLONE_CONFIG=/dev/null --tmpfs /tmp:size=512m \
    "${envs[@]}" \
    -v "$WORK_DIR:/work" \
    "${extra[@]}" \
    "$RCLONE_IMAGE" "$@"
}

# py_run script args... : runs a script from this directory with the pinned python image.
# The S3 client reads S3_ENDPOINT, S3_ACCESS_KEY and S3_SECRET_KEY from the environment.
py_run() {
  local net=() extra=() n
  read -r -a extra <<<"${PY_EXTRA_DOCKER_ARGS:-}"
  while IFS= read -r n; do net+=("$n"); done < <(_net_args)
  mkdir -p "$WORK_DIR"
  docker run --rm -i "${net[@]}" \
    --cpus 2 --memory 1g \
    --user "$(id -u):$(id -g)" -e HOME=/tmp --tmpfs /tmp:size=64m \
    -e S3_ENDPOINT -e S3_ACCESS_KEY -e S3_SECRET_KEY -e S3_REGION -e XATTR_PROBE_FORCE_FAIL \
    -v "$WORK_DIR:/work" -v "$SCRIPT_ROOT:/scripts:ro" \
    "${extra[@]}" \
    "$PY_IMAGE" python -I /scripts/s3lite.py "$@"
}

# rc_admin ENDPOINT ACCESS SECRET -- shell commands using the "rc" CLI shipped in the RustFS image.
# Credentials reach the container through the environment, not argv. The alias is called "t".
rc_admin() {
  local ep="$1" ak="$2" sk="$3" cmds="$4" net=() n
  shift 4
  while IFS= read -r n; do net+=("$n"); done < <(_net_args)
  RC_EP="$ep" RC_AK="$ak" RC_SK="$sk" docker run --rm "${net[@]}" --cpus 1 --memory 256m \
    -e RC_EP -e RC_AK -e RC_SK -e RC_NEWAK -e RC_NEWSK -e HOME=/tmp --tmpfs /tmp:size=16m \
    -v "$WORK_DIR:/work:ro" --entrypoint sh "$RUSTFS_IMAGE" \
    -c 'rc alias set t "$RC_EP" "$RC_AK" "$RC_SK" >/dev/null && '"$cmds"
}

# define_remote NAME ENDPOINT ACCESS SECRET [NO_CHECK_BUCKET]: exports RCLONE_CONFIG_<NAME>_* variables.
# provider=Other is the documented choice for a generic S3-compatible server.
# NO_CHECK_BUCKET=true stops rclone from trying to create buckets (use it for read-only sources).
define_remote() {
  local name="$1" endpoint="$2" ak="$3" sk="$4" nocheck="${5:-true}" up
  up="$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')"
  export "RCLONE_CONFIG_${up}_TYPE=s3"
  export "RCLONE_CONFIG_${up}_PROVIDER=Other"
  export "RCLONE_CONFIG_${up}_ENDPOINT=$endpoint"
  export "RCLONE_CONFIG_${up}_ACCESS_KEY_ID=$ak"
  export "RCLONE_CONFIG_${up}_SECRET_ACCESS_KEY=$sk"
  export "RCLONE_CONFIG_${up}_REGION=${S3_REGION:-us-east-1}"
  export "RCLONE_CONFIG_${up}_FORCE_PATH_STYLE=true"
  export "RCLONE_CONFIG_${up}_NO_CHECK_BUCKET=$nocheck"
}

# count_requests LOGFILE : prints "METHOD count" lines from an rclone --dump headers log.
count_requests() {
  awk '/^(GET|PUT|POST|DELETE|HEAD) .* HTTP\/1\.1/ {c[$1]++; t++} END {for (m in c) printf "%s %d\n", m, c[m]; printf "TOTAL %d\n", t}' "$1" | sort
}

# at_remote NEW BASE TIME : a copy of the rclone remote BASE that shows object versions as they
# were at TIME (UTC, "YYYY-MM-DD HH:MM:SS"). Use it instead of the global --s3-version-at flag:
# the global flag also applies to the destination remote and then every write fails with
# "can't modify or delete files in --s3-version-at mode".
at_remote() {
  local up_new up_base v suffix
  up_new="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
  up_base="$(printf '%s' "$2" | tr '[:lower:]' '[:upper:]')"
  while IFS= read -r v; do
    suffix="${v#RCLONE_CONFIG_"${up_base}"_}"
    export "RCLONE_CONFIG_${up_new}_${suffix}=${!v}"
  done < <(compgen -e | grep "^RCLONE_CONFIG_${up_base}_" || true)
  export "RCLONE_CONFIG_${up_new}_VERSION_AT=$3"
}
