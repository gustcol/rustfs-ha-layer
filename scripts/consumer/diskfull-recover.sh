#!/usr/bin/env bash
# Recovery for a full data volume: stop the node, copy the data to a larger volume, start the node on it.
# Used with the size-capped tmpfs volume of the disk-full test; on a real host the equivalent is growing
# the filesystem or moving the volume to a bigger disk.
#
#   diskfull-recover.sh <old-volume> <new-volume> <compose project dir> <container> -- <compose args...>
# Example compose args: -f compose.single.yaml -f compose.single.capped.yaml
# The new volume must already exist (docker volume create ... --opt o=size=128m,uid=10001,gid=10001).
# A tmpfs-backed volume loses its content when no container has it mounted: keep a holder container
# (sleep) running on both volumes while you do this, as diskfull-test.sh does.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
old=${1:?old volume}
new=${2:?new volume}
cdir=${3:?compose dir}
container=${4:?node container}
shift 4
[ "${1:-}" = "--" ] && shift
cargs=("$@")

docker stop -t 30 "$container" > /dev/null
echo "stopped $container"
docker run --rm --pull never --user 10001:10001 --cap-drop ALL --security-opt no-new-privileges:true --read-only \
    -v "$old:/from:ro" -v "$new:/to" --entrypoint sh "${CONSUMER_RUSTFS_IMAGE:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}" \
    -c 'cp -a /from/. /to/ && df -h /to | tail -n 1'
(cd "$cdir" && CONSUMER_DATA_VOLUME=$new docker compose "${cargs[@]}" up -d rustfs)
echo "started on $new"
