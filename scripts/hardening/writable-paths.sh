#!/usr/bin/env bash
# Finds out which paths RustFS 1.0.7 and HAProxy need to write, by measurement.
#
#   writable-paths.sh [name prefix]
#
# Step 1: run each image with a normal (writable) root filesystem and only the data volume
#         mounted, put real traffic through it (small objects, a 100 MB multipart upload, a
#         listing, deletes), then print `docker diff`: every path the container wrote
#         outside its volumes.
# Step 2: run RustFS again with `--read-only` and NO tmpfs at all, repeat the traffic, and
#         report whether it worked.
# Throwaway containers and volumes are named <prefix>-... and removed at the end. Credentials
# are random and exist only in the throwaway container's environment.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker mc dd cmp openssl

prefix=${1:-rustfsha-hard-wp}
rustfs=${RUSTFS_IMAGE:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}
haproxy=${HAPROXY_IMAGE:-haproxy:3.2.28-alpine@sha256:eafff59d618230cbbfac285637a1d4e8320b44f36d5fafde41926e86b2bb126e}
work=$(mktemp -d)
ak=$(openssl rand -hex 10)
sk=$(openssl rand -hex 20)
profile=()
if [ -n "${RUSTFS_APPARMOR_PROFILE:-}" ]; then profile=(--security-opt "apparmor=$RUSTFS_APPARMOR_PROFILE"); fi

cleanup() {
    docker rm -f "$prefix-a" "$prefix-b" "$prefix-h" > /dev/null 2>&1 || true
    docker volume rm -f "$prefix-va" "$prefix-vb" > /dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

traffic() { # traffic <host:port> <label>
    export MC_HOST_w="http://$ak:$sk@$1"
    local m="mc --config-dir $work/mc-$2 --no-color --quiet"
    local i
    $m mb w/wpbucket > /dev/null
    dd if=/dev/urandom of="$work/big" bs=1048576 count=100 status=none
    dd if=/dev/urandom of="$work/small" bs=1024 count=8 status=none
    for i in 1 2 3; do $m cp "$work/small" "w/wpbucket/s$i" > /dev/null; done
    $m cp "$work/big" w/wpbucket/big > /dev/null
    $m cp w/wpbucket/big "$work/big.back" > /dev/null
    cmp -s "$work/big" "$work/big.back"
    $m ls --recursive w/wpbucket > /dev/null
    $m rm --recursive --force w/wpbucket > /dev/null
}

start_rustfs() { # start_rustfs <name> <volume> <extra docker args...>
    local name=$1 vol=$2 port attempt
    shift 2
    for attempt in 1 2 3; do
        port=$(free_port $((18800 + RANDOM % 100)))
        if docker run -d --name "$name" --pull never --user 10001:10001 "${profile[@]}" -v "$vol:/data" \
            -e "RUSTFS_VOLUMES=/data/rustfs{0...3}" -e RUSTFS_ADDRESS=0.0.0.0:9000 -e RUSTFS_CONSOLE_ENABLE=false \
            -e "RUSTFS_ACCESS_KEY=$ak" -e "RUSTFS_SECRET_KEY=$sk" -e RUSTFS_UNSAFE_BYPASS_DISK_CHECK=true \
            -e RUSTFS_OBS_LOG_DIRECTORY= -p "127.0.0.1:$port:9000" "$@" "$rustfs" > /dev/null 2>&1; then
            echo "$port"
            return 0
        fi
        docker rm -f "$name" > /dev/null 2>&1 || true
    done
    return 1
}

wait_ready() { # wait_ready <port>
    local end=$((SECONDS + 120))
    until curl -fs -m 3 -o /dev/null "http://127.0.0.1:$1/health/ready"; do
        [ "$SECONDS" -lt "$end" ] || return 1
        sleep 2
    done
}

echo "== step 1: writable root filesystem, then docker diff"
docker volume create "$prefix-va" > /dev/null
p=$(start_rustfs "$prefix-a" "$prefix-va")
wait_ready "$p"
traffic "127.0.0.1:$p" a
echo "RustFS paths written outside the data volume:"
docker diff "$prefix-a" | sed 's/^/  /'
echo "(an empty list above means nothing outside /data was written)"

cat > "$work/h.cfg" << 'CFG'
global
    log stdout format raw local0
defaults
    mode http
    timeout connect 2s
    timeout client 30s
    timeout server 30s
frontend f
    bind *:8080
    default_backend b
backend b
    server s1 127.0.0.1:1 check inter 2s
frontend stats
    bind *:8404
    stats enable
    stats uri /stats
CFG
for attempt in 1 2 3; do
    if docker run -d --name "$prefix-h" --pull never -v "$work/h.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" -p "127.0.0.1:$(free_port $((18900 + RANDOM % 100))):8080" "${profile[@]}" "$haproxy" > /dev/null 2>&1; then break; fi
    docker rm -f "$prefix-h" > /dev/null 2>&1 || true
done
sleep 5
hp=$(docker port "$prefix-h" 8080/tcp | sed 's/.*://')
curl -s -m 3 -o /dev/null "http://127.0.0.1:$hp/" || true
curl -s -m 3 -o /dev/null "http://127.0.0.1:$hp/" || true
echo "HAProxy paths written outside its mounts after start-up and a request:"
docker diff "$prefix-h" | sed 's/^/  /'
echo "(an empty list means HAProxy writes nothing to its root filesystem)"

echo "== step 2: read-only root filesystem, no tmpfs at all"
docker volume create "$prefix-vb" > /dev/null
p=$(start_rustfs "$prefix-b" "$prefix-vb" --read-only)
if wait_ready "$p" && traffic "127.0.0.1:$p" b; then
    echo "PASS  RustFS with --read-only and no tmpfs: start-up, 100 MB multipart, list and delete all worked"
else
    echo "FAIL  RustFS needs a writable path beyond /data; last log lines:"
    docker logs --tail 5 "$prefix-b" 2>&1 | cut -c1-200
    exit 1
fi
