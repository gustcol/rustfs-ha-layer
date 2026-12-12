#!/usr/bin/env bash
# How much free space per drive does RustFS 1.0.7 need for DELETE (and for a small PUT) to work?
# A filler file outside the object namespace is written first, then the small-disk stack is filled
# through the API until PUT stops (free space 0). The canary is stopped so its probes do not eat space.
# For every wanted free size the filler is shrunk or grown until each drive has exactly that much free,
# then one DELETE goes through HAProxy and one 1 KiB PUT goes straight to a node (HAProxy would block
# it). A successful DELETE frees space, so the filler is grown again before the next step.
#
#   COMPOSE_FILES="-f docker-compose.mitigated.yaml ... -f compose.small-disk.yaml" MITIG_PROJECT=... \
#   MITIG_NETWORK=... MITIG_SECRETS_DIR=... tests/test-headroom.sh [FREE_KIB...]
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
files=${COMPOSE_FILES:?}
project=${MITIG_PROJECT:?}
net=${MITIG_NETWORK:?}
secrets=${MITIG_SECRETS_DIR:?}
steps=("$@")
[ ${#steps[@]} -gt 0 ] || steps=(0 1 2 4 8 12 16 20 24 28 32 64)
tools_image=${MITIG_TOOLS_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}

# shellcheck disable=SC2086  # COMPOSE_FILES is a list of options on purpose
compose() { (cd "$root" && docker compose $files "$@"); }
tool() { "$here/run-tool.sh" "$net" "$secrets" "$@"; }
avail_kib() { docker exec "${project}-node0-1" df -k /data | awk 'NR==2 { print $4 }'; }
on_volumes() { # run a shell command on every node volume
  local n
  for n in 0 1 2 3; do
    docker run --rm --user 10001:10001 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
      --security-opt apparmor=rustfs-hardening-default --network none --cpus 0.5 --memory 64m --pids-limit 32 \
      -v "${project}-node${n}-data:/data" "$tools_image" sh -c "$1" >/dev/null
  done
}

compose down -v >/dev/null 2>&1 || true
compose up -d >/dev/null 2>&1
for _ in $(seq 1 60); do
  line=$(tool ops 2>&1 || true)
  [[ $line == "PUT 200"* ]] && break
  sleep 2
done
on_volumes "dd if=/dev/zero of=/data/.filler bs=1024 count=512 2>/dev/null; sync"
tool fill --size 65536 --tag f
docker stop "${project}-canary-1" >/dev/null
sleep 2
echo "free per drive after the fill: $(avail_kib) KiB"

set_free() { # make every drive have exactly $1 KiB free, using the filler
  local want=$1 have
  have=$(avail_kib)
  if [ "$have" -lt "$want" ]; then
    on_volumes "truncate -s \$(( \$(stat -c %s /data/.filler) - ($want - $have) * 1024 )) /data/.filler; sync"
  elif [ "$have" -gt "$want" ]; then
    on_volumes "dd if=/dev/zero bs=1024 count=$((have - want)) >> /data/.filler 2>/dev/null; sync"
  fi
}

idx=0
for want in "${steps[@]}"; do
  set_free "$want"
  now=$(avail_kib)
  put=$(S3_ENDPOINT=node0:9000 tool try --size 1024 --tag f --delete-index 999999 | sed 's/ | DELETE.*//')
  del=$(tool try --size 1 --tag f --delete-index "$idx" | sed 's/.*| //')
  idx=$((idx + 1))
  echo "free $now KiB per drive: direct $put | through HAProxy $del"
done
