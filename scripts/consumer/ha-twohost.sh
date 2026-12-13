#!/usr/bin/env bash
# What a four-node cluster does when the nodes of one "host" disappear: stop two (2+2 split, one host lost), then three
# (3+1 split, the big host lost), then one (3+1 split, the small host lost). One host here, so this only imitates the
# loss by stopping the containers. <network> must be the cluster's backend network: it reaches the nodes directly.
#
#   ha-twohost.sh <network> <endpoint> <bucket> <app.env> <workdir> <node container>x4
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
net=${1:?} endpoint=${2:?} bucket=${3:?} creds=${4:?} work=${5:?}
shift 5
n=("$@")
[ "${#n[@]}" -eq 4 ] || die "need four node containers"
shared_dir "$work"
key=nt-ci-quorum-known
probe() {
    PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket" -e APP_ENV=/s/app.env -e "KNOWN_KEY=$key" -e "NODES=$NODES_URLS")
    PY_DOCKER_OPTS=(-v "$creds:/s/app.env:ro")
    run_py "$net" "$here/py/quorum.py"
}
NODES_URLS=$(printf 'http://%s:9000,' node0 node1 node2 node3 | sed 's/,$//')
wait_all() { for c in "${n[@]}"; do until [ "$(docker inspect -f '{{.State.Health.Status}}' "$c")" = healthy ]; do sleep 2; done; done; }
cat > "$work/seed.py" << 'PY'
import os, sys
sys.path.insert(0, "/init")
from s3admin import Client
env = dict(l.split("=", 1) for l in open("/s/app.env").read().split() if "=" in l)
c = Client(os.environ["S3_ENDPOINT"], env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"])
b = os.environ["S3_BUCKET"]
if sys.argv[1] == "put":
    print("seed", c.request("PUT", f"/{b}/nt-ci-quorum-known", body=b"known" * 20000).status)
else:
    print("cleanup", c.request("DELETE", f"/{b}/nt-ci-quorum-known").status)
PY
chmod 644 "$work/seed.py"
seedrun() { PY_ENV=(-e "S3_ENDPOINT=$endpoint" -e "S3_BUCKET=$bucket"); PY_DOCKER_OPTS=(-v "$creds:/s/app.env:ro"); run_py "$net" "$work/seed.py" "$1"; }
seedrun put
for case in "2:one host of a 2+2 split lost" "3:the large host of a 3+1 split lost" "1:the small host of a 3+1 split lost"; do
    k=${case%%:*}
    echo "=== $k node(s) stopped: ${case#*:}"
    stopl=("${n[@]:4-k:k}")
    docker stop -t 10 "${stopl[@]}" > /dev/null
    sleep 12
    probe
    docker start "${stopl[@]}" > /dev/null
    wait_all
    sleep 5
done
seedrun del
