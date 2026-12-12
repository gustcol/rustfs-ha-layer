#!/usr/bin/env bash
# Creates the .env (once, mode 600, never printed) and starts primary + target.
# Usage: run from the drill directory (default: the current directory).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$here/../lib/common.sh"

cd "${DRILL_DIR:-$PWD}"
if [ ! -f .env ]; then
  umask 077
  rnd() { openssl rand -hex "$1"; }
  free_port() {
    local p
    for p in $(seq "$1" "$(( $1 + 60 ))"); do
      if ! grep -q ":${p}\$" <<<"$(ss -ltn | awk '{print $4}')"; then echo "$p"; return; fi
    done
    die "no free port near $1"
  }
  p1="$(free_port "${BASE_PORT:-19431}")"
  p2="$(free_port "$(( p1 + 1 ))")"
  p3="$(free_port "$(( p2 + 1 ))")"
  p4="$(free_port "$(( p3 + 1 ))")"
  {
    echo "RUSTFS_IMAGE=$RUSTFS_IMAGE"
    echo "PRIMARY_PORT=$p1"
    echo "TARGET_PORT=$p2"
    echo "RESTORE_PORT=$p3"
    echo "COLD_PORT=$p4"
    echo "PRIMARY_ACCESS_KEY=pri$(rnd 6)"
    echo "PRIMARY_SECRET_KEY=$(rnd 20)"
    echo "TARGET_ACCESS_KEY=tgt$(rnd 6)"
    echo "TARGET_SECRET_KEY=$(rnd 20)"
    echo "APPARMOR_PROFILE=${APPARMOR_PROFILE:-docker-default}"
    echo "RESTORE_ACCESS_KEY=rst$(rnd 6)"
    echo "RESTORE_SECRET_KEY=$(rnd 20)"
  } > .env
  chmod 600 .env
  log "wrote .env (mode 600)"
fi
cp "$here/../compose.drill.yml" compose.yml
docker compose -p rustfsha-backup --env-file .env -f compose.yml --profile restore up -d primary target restore
for c in rustfsha-backup-primary rustfsha-backup-target rustfsha-backup-restore; do
  for _ in $(seq 1 60); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null)" = healthy ] && break
    sleep 2
  done
done
docker compose -p rustfsha-backup --env-file .env -f compose.yml ps --format 'table {{.Name}}\t{{.Status}}'
