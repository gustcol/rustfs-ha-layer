#!/usr/bin/env bash
# Run the rclone checks as the restricted user: copy out to a second S3 bucket, copy back with
# metadata, rclone check with the download comparison, multipart behavior.
#
#   run-rclone.sh <mode: base|multipart> <network> <endpoint> <bucket> <app.env> <backup-network> <backup-endpoint> <backup-bucket> <backup.env> [ca-file]
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

mode=${1:?mode}
net=${2:?network}
endpoint=${3:?endpoint}
bucket=${4:?bucket}
creds=${5:?app env file}
bnet=${6:?backup network}
bendpoint=${7:?backup endpoint}
bbucket=${8:?backup bucket}
bcreds=${9:?backup env file}
ca=${10:-}

opts=()
mapfile -t opts < <(tool_opts)
extra=()
if [ -n "$ca" ]; then extra=(-e S3_CA_FILE=/creds/ca.pem -v "$ca:/creds/ca.pem:ro"); fi
cid=$(docker create "${opts[@]}" --network "$net" --entrypoint sh \
    -e "BKP_SUFFIX=${BKP_SUFFIX:-}" -e "BKP_SAME_ENDPOINT=${BKP_SAME_ENDPOINT:-0}" -e "MODE=$mode" -e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e "BKP_ENDPOINT=$bendpoint" -e "BKP_BUCKET=$bbucket" \
    -v "$creds:/creds/app.env:ro" -v "$bcreds:/creds/bkp.env:ro" -v "$here/rclone/inner.sh:/inner.sh:ro" \
    "${extra[@]}" "$CONSUMER_RCLONE_IMAGE" /inner.sh)
trap 'docker rm -f "$cid" > /dev/null 2>&1' EXIT
if [ "$bnet" != "$net" ]; then docker network connect "$bnet" "$cid"; fi
docker start -a "$cid"
