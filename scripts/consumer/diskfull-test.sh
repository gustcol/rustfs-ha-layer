#!/usr/bin/env bash
# Disk-full test on a single node whose data volume is a 64 MiB tmpfs-backed Docker volume (made through
# Docker only), then recovery onto a 128 MiB volume. Run from the compose directory's parent work dir.
#
#   diskfull-test.sh <compose dir> <work dir> <secrets dir>
# Set CONSUMER_APPARMOR=1 on hosts that need compose.single.apparmor.yaml.
# Creates the project rustfsha-consumer-d1 (set CONSUMER_SUBNET to give its network an explicit subnet, see compose.subnet.yaml) and removes nothing else.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
cdir=${1:?compose dir}
work=${2:?work dir}
sdir=${3:?secrets dir}
export CONSUMER_PROJECT=rustfsha-consumer-d1 CONSUMER_NETWORK=rustfsha-consumer-d1-net CONSUMER_SECRETS_DIR=$sdir
export CONSUMER_BUCKET=consumer-data
v1=rustfsha-consumer-d1-capped
v2=rustfsha-consumer-d1-capped2
cfiles=(-f compose.single.yaml -f compose.single.capped.yaml)
[ "${CONSUMER_APPARMOR:-0}" != 1 ] || cfiles+=(-f compose.single.apparmor.yaml)
[ -z "${CONSUMER_SUBNET:-}" ] || cfiles+=(-f compose.subnet.yaml)
shared_dir "$work/d1"
: > "$work/d1/state"
shared_file "$work/d1/state"

docker volume create --driver local --opt type=tmpfs --opt device=tmpfs --opt o=size=64m,uid=10001,gid=10001 "$v1" > /dev/null
docker volume create --driver local --opt type=tmpfs --opt device=tmpfs --opt o=size=128m,uid=10001,gid=10001 "$v2" > /dev/null
# holder: keeps both tmpfs volumes mounted while the node is stopped
docker run -d --name consumer-d1-holder --pull never --read-only --cap-drop ALL --user 10001:10001 -v "$v1:/a" -v "$v2:/b" \
    --entrypoint sleep "${CONSUMER_RUSTFS_IMAGE:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}" 3600 > /dev/null
trap 'docker rm -f consumer-d1-holder > /dev/null 2>&1 || true' EXIT

(cd "$cdir" && CONSUMER_DATA_VOLUME=$v1 docker compose "${cfiles[@]}" up -d 2>&1 | tail -n 2)
state() {
    PY_ENV=(-e S3_ENDPOINT=http://rustfs:9000 -e "S3_BUCKET=$CONSUMER_BUCKET" -e APP_ENV=/s/app.env -e STATE=/w/state)
    PY_DOCKER_OPTS=(-v "$sdir/app.env:/s/app.env:ro" -v "$work/d1:/w")
    run_py "$CONSUMER_NETWORK" "$here/py/diskfull.py" "$@"
}
echo "=== fill"
state fill || true
echo "=== df inside the node"
docker exec rustfsha-consumer-d1-rustfs-1 df -h /data | tail -n 1
echo "=== delete while full"
cat > "$work/d1/del.py" << 'PY'
import sys
sys.path.insert(0, "/init")
from s3admin import Client
env = dict(l.split("=", 1) for l in open("/s/app.env").read().split() if "=" in l)
c = Client("http://rustfs:9000", env["S3_ACCESS_KEY"], env["S3_SECRET_KEY"])
keys = [l.split()[0] for l in open("/w/state")]
for k in keys[:2]:
    r = c.request("DELETE", "/consumer-data/" + k)
    print("DELETE", k, r.status, r.error_code())
PY
chmod 644 "$work/d1/del.py"
PY_ENV=()
PY_DOCKER_OPTS=(-v "$sdir/app.env:/s/app.env:ro" -v "$work/d1:/w")
run_py "$CONSUMER_NETWORK" "$work/d1/del.py"
echo "=== recovery onto the larger volume"
bash "$here/diskfull-recover.sh" "$v1" "$v2" "$cdir" rustfsha-consumer-d1-rustfs-1 -- "${cfiles[@]}"
export CONSUMER_DATA_VOLUME=$v2
until [ "$(docker inspect -f '{{.State.Health.Status}}' rustfsha-consumer-d1-rustfs-1)" = healthy ]; do sleep 2; done
echo "=== verify and resume"
state verify
state free 5
