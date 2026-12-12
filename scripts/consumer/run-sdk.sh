#!/usr/bin/env bash
# Run the SDK battery (@aws-sdk/client-s3 v3) as the restricted user.
#
#   run-sdk.sh <network> <endpoint> <bucket> <app.env> [other-bucket] [ca-file]
#
# Environment: BATTERY_LIST_KEYS, BATTERY_SKIP (see sdk/battery.mjs). Exit status 0 only if all checks pass.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

net=${1:?network}
endpoint=${2:?endpoint}
bucket=${3:?bucket}
creds=${4:?credentials env file}
other=${5:-}
ca=${6:-}

sdk_prepare
NODE_ENV=(-e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e "S3_CREDENTIALS_FILE=/creds/app.env"
    -e "S3_OTHER_BUCKET=$other" -e "BATTERY_LIST_KEYS=${BATTERY_LIST_KEYS:-2500}" -e "BATTERY_SKIP=${BATTERY_SKIP:-}")
NODE_DOCKER_OPTS=(-v "$creds:/creds/app.env:ro")
if [ -n "$ca" ]; then
    NODE_ENV+=(-e "S3_CA_FILE=/creds/ca.pem" -e "NODE_EXTRA_CA_CERTS=/creds/ca.pem")
    NODE_DOCKER_OPTS+=(-v "$ca:/creds/ca.pem:ro")
fi
run_node "$net" battery.mjs
