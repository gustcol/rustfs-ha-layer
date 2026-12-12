#!/usr/bin/env bash
# Induce conditions and show which signal moves. Needs the monitor override (collector and probe) on the stack.
#
#   mon-test.sh <network> <endpoint> <bucket> <app.env> <workdir> <node container> <volume>...
# Volumes are mounted read-only like the probe does. The fill step fills the volume: use a size-capped one.
# MON_NETWORK: the monitor add-on's mon network, where the collector's Prometheus output is
# (default rustfsha-consumer-single-mon). The probe joins it as a second network.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
net=${1:?} endpoint=${2:?} bucket=${3:?} creds=${4:?} work=${5:?} node=${6:?}
shift 6
vols=("$@")
shared_dir "$work"
probe() {
    PY_ENV=(-e "PROBE_TARGETS=$endpoint" -e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env -e COLLECTOR_URL=http://metrics:8889)
    PY_DOCKER_OPTS=(--network "${MON_NETWORK:-rustfsha-consumer-single-mon}" -v "$creds:/s/app.env:ro")
    local i=0
    for v in "${vols[@]}"; do PY_DOCKER_OPTS+=(-v "$v:/vols/$i:ro"); i=$((i + 1)); done
    run_py "$net" "$CONSUMER_COMPOSE_DIR/monitor/probe.py" --once
}
induce() {
    PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env)
    PY_DOCKER_OPTS=(-v "$creds:/s/app.env:ro" -v "$work:/w")
    run_py "$net" "$here/py/mon_induce.py" "$@"
}
show() { probe | grep -E "$1" | sed 's/^/    /'; }
SIG='ready_http_status|canary_success|volume_free_ratio|multipart_open|trash_bytes|s3_requests_total'
echo "=== 0 baseline"; show "$SIG"
echo "=== 1 failed requests: 60 requests answering 403 or 404"; induce 4xx 60; sleep 12; show 's3_requests_total'
echo "=== 2 abandoned multipart uploads: 3 open uploads"; induce multipart 3; show 'multipart'
echo "=== 3 trash: overwrite a 3 MiB object"; induce overwrite; show 'trash'
echo "=== 4 unresponsive node: docker pause for 15 s"
docker pause "$node" > /dev/null; show 'ready_http_status|canary'; docker unpause "$node" > /dev/null; sleep 3
echo "=== 5 disk full: fill the volume"; induce fill; sleep 12; show "$SIG"
echo "=== 6 clean up"; induce clean >/dev/null 2>&1; echo "finished"
