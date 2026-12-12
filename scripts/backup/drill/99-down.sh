#!/usr/bin/env bash
# Removes this drill's containers, volumes and network. It only touches names that start with
# rustfsha-backup. It never runs a global prune. The plain-directory target is deleted too.
set -euo pipefail
cd "${DRILL_DIR:-$PWD}"
docker compose -p rustfsha-backup --env-file .env -f compose.yml --profile restore --profile cold down -v --remove-orphans
# Containers and volumes created outside compose by step 10 and step 8.
for c in rustfsha-backup-coldbad rustfsha-backup-hot rustfsha-backup-killme; do
  docker rm -f "$c" >/dev/null 2>&1 || true
done
for v in rustfsha-backup_coldbad_data rustfsha-backup_hot_data; do
  docker volume rm "$v" >/dev/null 2>&1 || true
done
# Data written by the tool containers is owned by the invoking user, so a plain rm is enough.
rm -rf ./fs-target
echo "remaining rustfsha-backup containers: $(docker ps -a --filter name=rustfsha-backup -q | wc -l)"
echo "remaining rustfsha-backup volumes: $(docker volume ls -q --filter name=rustfsha-backup | wc -l)"
