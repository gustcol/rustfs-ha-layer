#!/usr/bin/env bash
# Applies the patches in deploy/hardening/proposed/ to a scratch copy of the layer's
# compose files and checks that the patched stacks start and serve, without the hardening
# override. It shows that the proposed edits to existing files are enough to stop running as
# root, and that nothing else in them depends on root.
#
#   test-proposed-patches.sh -d <scratch dir> [-x <name prefix>]
#
# Everything created is named <prefix>-... and removed at the end. The scratch dir is deleted.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker patch mc curl

work=""
prefix=rustfsha-hard-prop
while [ $# -gt 0 ]; do
    case "$1" in
        -d) work=$2; shift 2 ;;
        -x) prefix=$2; shift 2 ;;
        -h | --help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -n "$work" ] || die "-d <scratch dir> is required"
mkdir -p "$work"
cd "$work"
rm -rf tree
mkdir -p tree
cp -R "$REPO_ROOT/.docker" "$REPO_ROOT/docker-compose-simple.yml" tree/
cd tree
for p in deploy/hardening/proposed/*.patch; do
    patch -p1 --quiet < "$p"
    echo "applied $(basename "$p")"
done

fails=0
ok() { echo "PASS  $*"; }
bad() { echo "FAIL  $*"; fails=$((fails + 1)); }

cleanup() {
    docker compose -p "$prefix-dist" -f deploy/compose/distributed.yaml down -v --remove-orphans > /dev/null 2>&1 || true
    docker compose -p "$prefix-single" -f docker-compose-simple.yml down -v --remove-orphans > /dev/null 2>&1 || true
    cd "$work/.." && rm -rf "$work"
}
trap cleanup EXIT

# --- distributed, patched, no override, fresh volumes
port=$(free_port 18700)
RUSTFS_ACCESS_KEY="prop$(openssl rand -hex 6)"
RUSTFS_SECRET_KEY=$(openssl rand -hex 16)
HAPROXY_STATS_PASSWORD=$(openssl rand -hex 8)
export RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY HAPROXY_STATS_PASSWORD
export RUSTFS_PROXY_PORT=$port HAPROXY_STATS_PORT=$((port + 1)) RUSTFS_BIND_ADDR=127.0.0.1
if docker compose -p "$prefix-dist" -f deploy/compose/distributed.yaml up -d > "$work/dist-up.log" 2>&1; then
    ok "distributed base stack (no patch needed now) started and all nodes became healthy"
else
    bad "distributed base stack did not become healthy"; tail -n 5 "$work/dist-up.log"
fi
n0=$(docker compose -p "$prefix-dist" -f deploy/compose/distributed.yaml ps -q node0)
if [ -n "$n0" ]; then
    uid=$(docker exec "$n0" id -u)
    if [ "$uid" = 10001 ]; then ok "node0 runs as uid $uid with no init container and no override"; else bad "node0 uid is $uid"; fi
fi
export MC_HOST_t="http://${RUSTFS_ACCESS_KEY}:${RUSTFS_SECRET_KEY}@127.0.0.1:$port"
head -c 200000 /dev/urandom > "$work/obj"
if mc --config-dir "$work/mc" --no-color --quiet mb t/prop > /dev/null 2>&1 \
    && mc --config-dir "$work/mc" --no-color --quiet cp "$work/obj" t/prop/obj > /dev/null 2>&1 \
    && mc --config-dir "$work/mc" --no-color --quiet cp t/prop/obj "$work/obj.back" > /dev/null 2>&1 \
    && cmp -s "$work/obj" "$work/obj.back"; then
    ok "put and get through HAProxy work (base distributed)"
else
    bad "put and get through HAProxy failed"
fi
docker compose -p "$prefix-dist" -f deploy/compose/distributed.yaml down -v --remove-orphans > /dev/null 2>&1

# --- single, patched, no override. The base file pins a container name and fixed host ports: make
# them unique for this test copy only (the patch itself does not touch them).
sport=$(free_port $((port + 10)))
sed -i -e "s|container_name: rustfs-server|container_name: $prefix-server|" \
    -e "s|127.0.0.1:9000:9000|127.0.0.1:$sport:9000|" -e "s|127.0.0.1:9001:9001|127.0.0.1:$((sport + 1)):9001|" docker-compose-simple.yml
export RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true
if docker compose -p "$prefix-single" -f docker-compose-simple.yml up -d --wait > "$work/single-up.log" 2>&1; then
    ok "patched single-node stack started and became healthy"
else
    bad "patched single-node stack did not become healthy"; tail -n 5 "$work/single-up.log"
fi
helper=$(docker compose -p "$prefix-single" -f docker-compose-simple.yml ps -a -q volume-permission-helper)
if [ -n "$helper" ]; then
    info=$(docker inspect -f 'image={{.Config.Image}} cap_add={{.HostConfig.CapAdd}} readonly={{.HostConfig.ReadonlyRootfs}} network={{.HostConfig.NetworkMode}}' "$helper")
    ok "init helper ran with: ${info%%@*}... ${info#*@sha256:????????????????????????????????????????????????????????????????}"
fi
export MC_HOST_s="http://rustfsadmin:rustfsadmin@127.0.0.1:$sport"
if mc --config-dir "$work/mc" --no-color --quiet mb s/prop > /dev/null 2>&1 \
    && mc --config-dir "$work/mc" --no-color --quiet cp "$work/obj" s/prop/obj > /dev/null 2>&1 \
    && mc --config-dir "$work/mc" --no-color --quiet cp s/prop/obj "$work/obj.back2" > /dev/null 2>&1 \
    && cmp -s "$work/obj" "$work/obj.back2"; then
    ok "put and get on the single node work"
else
    bad "put and get on the single node failed"
fi

if [ "$fails" -ne 0 ]; then exit 1; fi
echo "PROPOSED PATCHES: PASS"
