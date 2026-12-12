#!/usr/bin/env bash
# Replace one cluster node's drive with an empty volume and measure the heal.
# Steps: write acknowledged objects, stop the node, delete and recreate its (own) volume, start it, wait until it is
# healthy and until its volume holds a copy of every object, then verify every object through the proxy.
#
#   ha-replace.sh <network> <endpoint> <bucket> <app.env> <workdir> <compose dir> <node service> <volume> -- <compose args...>
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
net=${1:?} endpoint=${2:?} bucket=${3:?} creds=${4:?} work=${5:?} cdir=${6:?} svc=${7:?} vol=${8:?}
shift 8
[ "${1:-}" = "--" ] && shift
cargs=("$@")
shared_dir "$work"
: > "$work/acked.log"
shared_file "$work/acked.log"

kt() { # kt <args...>
    local opts=()
    mapfile -t opts < <(tool_opts)
    docker run "${opts[@]}" --network "$net" -e PYTHONDONTWRITEBYTECODE=1 -e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env \
        -v "$creds:/s/app.env:ro" -v "$work:/w" -v "$CONSUMER_INIT_DIR:/init:ro" -v "$here/py/killtest.py:/tool/killtest.py:ro" \
        "$CONSUMER_PYTHON_IMAGE" python -I -B /tool/killtest.py "$@"
}
count_vol() { # number of xl.meta files of the application bucket on the volume
    docker run --rm --pull never --user 10001:10001 --cap-drop ALL --read-only -v "$vol:/v:ro" --entrypoint sh \
        "${CONSUMER_RUSTFS_IMAGE:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}" \
        -c "find /v/$bucket -name xl.meta 2>/dev/null | grep -c nt-ci-kill- || true"
}

kt write /w/acked.log 25 > /dev/null
total=$(wc -l < "$work/acked.log")
echo "wrote $total acknowledged objects"
container=$(cd "$cdir" && docker compose "${cargs[@]}" ps -q "$svc")
docker stop -t 30 "$container" > /dev/null
(cd "$cdir" && docker compose "${cargs[@]}" rm -f "$svc" > /dev/null 2>&1)
docker volume rm "$vol" > /dev/null
docker volume create "$vol" > /dev/null
echo "node $svc stopped, its volume deleted and recreated empty"
t0=$(date +%s)
(cd "$cdir" && docker compose "${cargs[@]}" up -d --no-deps "$svc" 2>&1 | tail -n 1)
container=$(cd "$cdir" && docker compose "${cargs[@]}" ps -q "$svc")
until [ "$(docker inspect -f '{{.State.Health.Status}}' "$container")" = healthy ]; do sleep 1; done
echo "healthy after $(($(date +%s) - t0)) s"
last=-1
for _ in $(seq 1 600); do
    c=$(count_vol)
    if [ "$c" != "$last" ]; then echo "t+$(($(date +%s) - t0)) s: objects on the replaced volume: $c of $total"; last=$c; fi
    [ "$c" -ge "$total" ] && break
    sleep 5
done
echo "heal complete after $(($(date +%s) - t0)) s (objects on the replaced volume: $last of $total)"
kt verify /w/acked.log | tail -n 1
kt clean /w/acked.log
