#!/usr/bin/env bash
# SIGKILL cycles under a write load. Every object acknowledged with HTTP 200 is logged by the writer and
# verified by SHA-256 after each restart. Destructive: kills the listed node containers.
#
#   kill-cycles.sh <cycles> <network> <endpoint> <bucket> <app.env> <workdir> <container>...
# <container>... are the node containers killed together (all nodes of a cluster, or the single node).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
cycles=${1:?cycles}
net=${2:?network}
endpoint=${3:?endpoint}
bucket=${4:?bucket}
creds=${5:?app env file}
work=${6:?work dir}
shift 6
nodes=("$@")
shared_dir "$work"
log=$work/acked.log
: > "$log"
shared_file "$log"

py() { # py <detach 0|1> <name> <args...>
    local detach=$1 name=$2
    shift 2
    local opts=()
    mapfile -t opts < <(tool_opts)
    local d=()
    [ "$detach" = 1 ] && d=(-d --name "$name")
    docker run "${d[@]}" "${opts[@]}" --network "$net" -e PYTHONDONTWRITEBYTECODE=1 \
        -e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env \
        -v "$creds:/s/app.env:ro" -v "$work:/w" -v "$CONSUMER_INIT_DIR:/init:ro" -v "$here/py/killtest.py:/tool/killtest.py:ro" \
        "$CONSUMER_PYTHON_IMAGE" python -I -B /tool/killtest.py "$@"
}
wait_ready() {
    local n
    for _ in $(seq 1 120); do
        n=0
        for c in "${nodes[@]}"; do
            [ "$(docker inspect -f '{{.State.Health.Status}}' "$c" 2> /dev/null)" = healthy ] && n=$((n + 1))
        done
        [ "$n" -eq "${#nodes[@]}" ] && return 0
        sleep 2
    done
    return 1
}

fail=0
for i in $(seq 1 "$cycles"); do
    name=consumer-killwriter-$$-$i
    py 1 "$name" write /w/acked.log 90 > /dev/null
    sleep $((3 + RANDOM % 6))
    docker kill -s KILL "${nodes[@]}" > /dev/null
    sleep 1
    docker rm -f "$name" > /dev/null 2>&1 || true
    docker start "${nodes[@]}" > /dev/null
    if ! wait_ready; then echo "FAIL cycle $i: nodes not healthy again"; fail=1; break; fi
    # an endpoint answering /health/ready is not yet admitting requests on every path; allow for it
    out=$(py 0 x verify /w/acked.log 2>&1 | tail -n 3) || { echo "FAIL cycle $i: $out"; fail=1; }
    echo "cycle $i: $(wc -l < "$log") acknowledged so far; $(echo "$out" | tail -n 1)"
done
py 0 x verify /w/acked.log | tail -n 2
py 0 x clean /w/acked.log || true
echo "RESULT $([ $fail -eq 0 ] && echo PASS || echo FAIL) cycles=$cycles"
exit $fail
