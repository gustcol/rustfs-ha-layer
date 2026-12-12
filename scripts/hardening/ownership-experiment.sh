#!/usr/bin/env bash
# Shows when the RustFS 1.0.7 image can write its data directory as uid 10001 and when it
# cannot, which is the reason a stack might have been given `user: root`.
#
#   ownership-experiment.sh [image] [name prefix]
#
# Three cases, each run as the image's default user with a read-write root:
#   1. a fresh named volume mounted at /data (the distributed stack's layout)
#   2. a fresh named volume mounted at /data/rustfs0 (the single-node layout)
#   3. a fresh bind mount of a host directory owned by the invoking user
# Everything it creates is named <prefix>-... and removed at the end.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker mktemp

image=${1:-rustfs/rustfs:1.0.7}
prefix=${2:-rustfsha-hard-ownership}
tmp=$(mktemp -d)
cleanup() {
    docker volume rm -f "$prefix-v1" "$prefix-v2" > /dev/null 2>&1 || true
    rm -rf "$tmp"
}
trap cleanup EXIT

run() {
    # run <label> <volume or host path> <mount point> <directory to create>
    local label=$1 src=$2 mp=$3 dir=$4 out
    out=$(docker run --rm --pull never --entrypoint sh -v "$src:$mp" "$image" -c \
        "echo uid=\$(id -u) mountpoint-owner=\$(stat -c %u $mp); mkdir -p $dir && echo mkdir-ok" 2>&1 || true)
    printf '%-40s %s\n' "$label" "$(tr '\n' ' ' <<< "$out")"
}

run "1. named volume at /data" "$prefix-v1" /data /data/rustfs0
run "2. named volume at /data/rustfs0" "$prefix-v2" /data/rustfs0 /data/rustfs0/.rustfs
mkdir -p "$tmp/bind"
run "3. bind mount of a host directory" "$tmp/bind" /data /data/rustfs0
