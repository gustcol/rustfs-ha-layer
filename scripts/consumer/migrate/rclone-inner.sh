#!/bin/sh
# shellcheck disable=SC2086  # $common is a list of flags on purpose
# Runs inside the rclone container (busybox sh). Copies or syncs one S3 bucket prefix to another, keeping user
# metadata and Content-Type (-M), comparing by checksum, never creating the bucket.
#
#   rclone-inner.sh <copy|sync|preview|clean> <prefix>   (clean deletes the prefix on both sides: test use only)
# Environment: SRC_ENDPOINT, SRC_BUCKET, DST_ENDPOINT, DST_BUCKET; credential files /creds/src.env and /creds/dst.env
# (S3_ACCESS_KEY / S3_SECRET_KEY lines); optional SRC_CA / DST_CA; MAX_DELETE for sync (default 100).
set -eu
mode=${1:?mode}
prefix=${2:-mig/}
export RCLONE_CONFIG=/dev/null
# shellcheck disable=SC1091
. /creds/src.env
export RCLONE_CONFIG_SRC_TYPE=s3 RCLONE_CONFIG_SRC_PROVIDER=Other RCLONE_CONFIG_SRC_ENDPOINT="$SRC_ENDPOINT"
export RCLONE_CONFIG_SRC_ACCESS_KEY_ID="$S3_ACCESS_KEY" RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY="$S3_SECRET_KEY"
export RCLONE_CONFIG_SRC_FORCE_PATH_STYLE=true RCLONE_CONFIG_SRC_NO_CHECK_BUCKET=true
# shellcheck disable=SC1091
. /creds/dst.env
export RCLONE_CONFIG_DST_TYPE=s3 RCLONE_CONFIG_DST_PROVIDER=Other RCLONE_CONFIG_DST_ENDPOINT="$DST_ENDPOINT"
export RCLONE_CONFIG_DST_ACCESS_KEY_ID="$S3_ACCESS_KEY" RCLONE_CONFIG_DST_SECRET_ACCESS_KEY="$S3_SECRET_KEY"
export RCLONE_CONFIG_DST_FORCE_PATH_STYLE=true RCLONE_CONFIG_DST_NO_CHECK_BUCKET=true
# rclone has no per-remote CA option for s3: the CA is the global --ca-cert (RCLONE_CA_CERT), which replaces the
# system roots. Trust the system roots plus each private CA given, so either side may use a public certificate.
if [ -n "${SRC_CA:-}${DST_CA:-}" ]; then
    cat /etc/ssl/certs/ca-certificates.crt ${SRC_CA:+"$SRC_CA"} ${DST_CA:+"$DST_CA"} > /tmp/ca-bundle.pem
    export RCLONE_CA_CERT=/tmp/ca-bundle.pem
fi

common="-M --checksum --transfers 16 --checkers 16 --stats-one-line --stats 0 -v"
case "$mode" in
    copy) exec rclone copy "SRC:$SRC_BUCKET/$prefix" "DST:$DST_BUCKET/$prefix" $common ;;
    sync) exec rclone sync "SRC:$SRC_BUCKET/$prefix" "DST:$DST_BUCKET/$prefix" $common --max-delete "${MAX_DELETE:-100}" ;;
    preview) exec rclone sync "SRC:$SRC_BUCKET/$prefix" "DST:$DST_BUCKET/$prefix" $common --dry-run --max-delete "${MAX_DELETE:-100}" ;;
    clean) rclone delete "SRC:$SRC_BUCKET/$prefix" -v --stats 0 || true; exec rclone delete "DST:$DST_BUCKET/$prefix" -v --stats 0 ;;
    *) echo "unknown mode $mode" >&2; exit 2 ;;
esac
