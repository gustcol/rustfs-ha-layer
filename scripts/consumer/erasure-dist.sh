#!/usr/bin/env bash
# Measure the time from DeleteObject (or overwrite) until no byte of the old content is left on any
# data volume of a running stack. See py/erasure.py.
#
#   erasure-dist.sh <network> <endpoint> <bucket> <app.env> <volume>... [-- erasure.py options]
# The volumes are mounted read-only; the tool runs as uid 10001.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
net=${1:?network}
endpoint=${2:?endpoint}
bucket=${3:?bucket}
creds=${4:?app env file}
shift 4
vols=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do vols+=("$1"); shift; done
[ "${1:-}" = "--" ] && shift
PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env)
PY_DOCKER_OPTS=(-v "$creds:/s/app.env:ro")
i=0
for v in "${vols[@]}"; do PY_DOCKER_OPTS+=(-v "$v:/vols/$i:ro"); i=$((i + 1)); done
run_py "$net" "$here/py/erasure.py" "${@:-dist}"
