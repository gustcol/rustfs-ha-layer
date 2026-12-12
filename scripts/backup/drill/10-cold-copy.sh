#!/usr/bin/env bash
# Step 10: filesystem-level alternative, tested only on this drill's own Docker volumes.
# Stop the primary, copy its data directory (volume) with ownership preserved, start a new
# container on the copy and verify it against the manifest. Also two negative cases:
# copy without ownership, and copy of a running server.
# The ZFS snapshot variant is NOT executed here; see docs/BACKUP-RESTORE.md.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/drill-env.sh
. "$here/../lib/drill-env.sh"
out="$RESULTS/10-cold.txt"
: > "$out"
say() { printf '%s\n' "$*" | tee -a "$out" >&2; }
compose() { docker compose -p rustfsha-backup --env-file "$DRILL_DIR/.env" -f "$DRILL_DIR/compose.yml" --profile cold "$@"; }
# vol_run VOLUME_ARGS... -- command : run a shell command in the RustFS image (alpine userland), as root.
vol_run() { docker run --rm --user 0 --cpus 2 --memory 512m --entrypoint sh "$@"; }
wait_healthy() { # container seconds
  local i
  for ((i = 0; i < $2; i++)); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null)" = healthy ] && return 0
    sleep 1
  done
  return 1
}

say "== 10a cold copy of the data directory"
compose create cold >/dev/null 2>&1 || true
say "data dir size: $(vol_run -v rustfsha-backup_primary_data:/src:ro "$RUSTFS_IMAGE" -c 'du -sh /src | cut -f1') ; files: $(vol_run -v rustfsha-backup_primary_data:/src:ro "$RUSTFS_IMAGE" -c 'find /src -type f | wc -l')"
say "owner of the data dir contents: $(vol_run -v rustfsha-backup_primary_data:/src:ro "$RUSTFS_IMAGE" -c 'stat -c %u:%g /src /src/.rustfs.sys 2>/dev/null | tr "\n" " "')"
t0="$(now_s)"
docker stop rustfsha-backup-primary >/dev/null
say "stop (graceful): $(elapsed_since "$t0")s"
t1="$(now_s)"
vol_run -v rustfsha-backup_primary_data:/src:ro -v rustfsha-backup_cold_data:/dst "$RUSTFS_IMAGE" -c 'cp -a /src/. /dst/ && sync'
say "copy (cp -a): $(elapsed_since "$t1")s"
t2="$(now_s)"
docker start rustfsha-backup-primary >/dev/null
if wait_healthy rustfsha-backup-primary 120; then say "primary ready again after $(elapsed_since "$t2")s"; else say "primary did not become healthy"; fi
t3="$(now_s)"
compose up -d cold >/dev/null 2>&1
if wait_healthy rustfsha-backup-cold 180; then say "cold start: ready after $(elapsed_since "$t3")s"; else say "cold start: NOT ready within 180s"; docker logs --tail 15 rustfsha-backup-cold 2>&1 | cut -c1-240 | tee -a "$out" >&2; fi
rc=0
verify_s3 cold v1 cold-copy --ignore-extra "" || rc=$?
say "cold copy verified against manifest v1: exit=$rc"
tr ',' '\n' < "$RESULTS/verify-cold-copy.json" | head -6 | tee -a "$out" >&2

say "== 10b copy without ownership (cp -r as root): does the container start?"
docker stop rustfsha-backup-cold >/dev/null
docker volume create rustfsha-backup_coldbad_data >/dev/null
vol_run -v rustfsha-backup_cold_data:/src:ro -v rustfsha-backup_coldbad_data:/dst "$RUSTFS_IMAGE" -c 'cp -r /src/. /dst/'
say "owner of copied files without -a: $(vol_run -v rustfsha-backup_coldbad_data:/dst:ro "$RUSTFS_IMAGE" -c 'stat -c %u:%g /dst')"
docker run -d --name rustfsha-backup-coldbad --cpus 2 --memory 2g --network "$DOCKER_NETWORK" \
  -e RUSTFS_VOLUMES=/data -e RUSTFS_ADDRESS=0.0.0.0:9000 -e RUSTFS_CONSOLE_ENABLE=false \
  -e RUSTFS_ACCESS_KEY="$PRIMARY_ACCESS_KEY" -e RUSTFS_SECRET_KEY="$PRIMARY_SECRET_KEY" \
  -v rustfsha-backup_coldbad_data:/data "$RUSTFS_IMAGE" >/dev/null
sleep 20
say "status: $(docker inspect -f '{{.State.Status}} exit={{.State.ExitCode}} health={{.State.Health.Status}}' rustfsha-backup-coldbad 2>/dev/null || true)"
docker logs --tail 8 rustfsha-backup-coldbad 2>&1 | cut -c1-260 | tee -a "$out" >&2 || true
docker rm -f rustfsha-backup-coldbad >/dev/null 2>&1 || true

say "== 10c copy of a running server while a writer is active (what a naive file copy gives)"
use_s3 primary
py_run req PUT /tenant-hot | head -1 >&2
py_run writer --bucket tenant-hot --seconds 40 --interval 0.02 --journal /work/10-hot-journal.jsonl > "$RESULTS/10-hot-writer.json" &
wpid=$!
sleep 6
docker volume create rustfsha-backup_hot_data >/dev/null
t4="$(now_s)"
vol_run -v rustfsha-backup_primary_data:/src:ro -v rustfsha-backup_hot_data:/dst "$RUSTFS_IMAGE" -c 'cp -a /src/. /dst/'
say "hot copy took $(elapsed_since "$t4")s"
wait "$wpid" || true
docker run -d --name rustfsha-backup-hot --cpus 2 --memory 2g --network "$DOCKER_NETWORK" \
  -e RUSTFS_VOLUMES=/data -e RUSTFS_ADDRESS=0.0.0.0:9000 -e RUSTFS_CONSOLE_ENABLE=false \
  -e RUSTFS_ACCESS_KEY="$PRIMARY_ACCESS_KEY" -e RUSTFS_SECRET_KEY="$PRIMARY_SECRET_KEY" \
  -v rustfsha-backup_hot_data:/data "$RUSTFS_IMAGE" >/dev/null
sleep 25
say "hot copy container: $(docker inspect -f '{{.State.Status}} health={{.State.Health.Status}}' rustfsha-backup-hot 2>/dev/null || true)"
COLD_URL="http://rustfsha-backup-hot:9000"
export S3_ENDPOINT="$COLD_URL" S3_ACCESS_KEY="$PRIMARY_ACCESS_KEY" S3_SECRET_KEY="$PRIMARY_SECRET_KEY"
rc=0
py_run verify --manifest-dir /work/manifests/v1 --ignore-extra "" > "$RESULTS/10c-hot-verify.json" || rc=$?
say "hot copy verified against v1 (buckets that were idle during the copy): exit=$rc"
tr ',' '\n' < "$RESULTS/10c-hot-verify.json" | head -6 | tee -a "$out" >&2
py_run ls tenant-hot --prefix live/ 2>&1 | grep -c '"key"' | sed 's/^/live\/ objects visible in the hot copy: /' | tee -a "$out" >&2 || true
docker rm -f rustfsha-backup-hot >/dev/null 2>&1 || true
