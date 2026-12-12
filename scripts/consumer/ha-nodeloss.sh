#!/usr/bin/env bash
# One node at a time is killed (SIGKILL) and one is stopped (SIGTERM), each for about 25 s, under a read and
# write loop through the proxy as the restricted user. See py/haloop.py for what is checked.
#
#   ha-nodeloss.sh <network> <endpoint> <bucket> <app.env> <node container>...   (at least three containers)
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
net=${1:?network}
endpoint=${2:?endpoint}
bucket=${3:?bucket}
creds=${4:?app env}
shift 4
nodes=("$@")
[ "${#nodes[@]}" -ge 3 ] || die "need at least three node containers"

healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2> /dev/null)" = healthy ]; }
wait_healthy() { for _ in $(seq 1 90); do healthy "$1" && return 0; sleep 2; done; return 1; }

name=consumer-haloop-$$
opts=()
mapfile -t opts < <(tool_opts | grep -v -x -e --rm)
# no --rm here: the log is read after the container exits
docker run -d --name "$name" "${opts[@]}" --network "$net" -e PYTHONDONTWRITEBYTECODE=1 \
    -e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env \
    -v "$creds:/s/app.env:ro" -v "$CONSUMER_INIT_DIR:/init:ro" -v "$here/py/haloop.py:/tool/haloop.py:ro" \
    "$CONSUMER_PYTHON_IMAGE" python -I -B /tool/haloop.py run 170 60 > /dev/null
trap 'docker rm -f "$name" > /dev/null 2>&1 || true' EXIT
t0=$(date +%s)
stamp() { echo "t+$(($(date +%s) - t0))s $*"; }
sleep 15
stamp "SIGKILL ${nodes[1]}"; docker kill -s KILL "${nodes[1]}" > /dev/null
sleep 25
stamp "start ${nodes[1]}"; docker start "${nodes[1]}" > /dev/null
wait_healthy "${nodes[1]}" && stamp "${nodes[1]} healthy again"
sleep 20
stamp "SIGTERM ${nodes[2]}"; docker stop -t 30 "${nodes[2]}" > /dev/null
sleep 25
stamp "start ${nodes[2]}"; docker start "${nodes[2]}" > /dev/null
wait_healthy "${nodes[2]}" && stamp "${nodes[2]} healthy again"
docker wait "$name" > /dev/null
docker logs "$name" 2>&1 | tail -n 5
