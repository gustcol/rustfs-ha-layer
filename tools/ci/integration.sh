#!/usr/bin/env bash
# Bring up the distributed stack (4 RustFS nodes behind HAProxy) with the official image, wait
# until HAProxy reports every node up, run the S3 smoke test through HAProxy, then tear down.
#
#   tools/ci/integration.sh            run and always tear down
#   KEEP=1 tools/ci/integration.sh     leave the stack running
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/../.." && pwd)"
cd "${root}/deploy/compose"

export RUSTFS_PROJECT_NAME="${RUSTFS_PROJECT_NAME:-rustfs-ha-ci}"
export RUSTFS_PROXY_PORT="${RUSTFS_PROXY_PORT:-18090}" HAPROXY_STATS_PORT="${HAPROXY_STATS_PORT:-18405}"
RUSTFS_ACCESS_KEY="$(openssl rand -hex 12)"
RUSTFS_SECRET_KEY="$(openssl rand -hex 24)"
HAPROXY_STATS_PASSWORD="$(openssl rand -hex 16)"
export RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY HAPROXY_STATS_PASSWORD
dc() { docker compose -f distributed.yaml -f "${here}/compose-haproxy-nofile.yaml" "$@"; }

teardown() {
  local rc=$?
  if [[ "${rc}" -ne 0 ]]; then dc ps -a || true; dc logs --no-color --tail 50 || true; fi
  if [[ -z "${KEEP:-}" ]]; then dc down -v --remove-orphans >/dev/null 2>&1 || true; fi
  exit "${rc}"
}
trap teardown EXIT

start=$(date +%s)
dc up -d --wait --wait-timeout 420
echo "stack healthy after $(( $(date +%s) - start ))s"

# HAProxy must see all four nodes up before the test, not just one.
for _ in $(seq 1 60); do
  # Credentials go to curl on stdin as a config file, never on its command line.
  up="$(printf 'user = "admin:%s"\n' "${HAPROXY_STATS_PASSWORD}" |
    curl -fsS -K - "http://127.0.0.1:${HAPROXY_STATS_PORT}/stats;csv" |
    awk -F, '$1=="rustfs_distributed" && $2 ~ /^node/ && $18=="UP"' | wc -l | tr -d ' ')" || up=0
  [[ "${up}" == 4 ]] && break
  sleep 2
done
echo "HAProxy servers up: ${up}/4"
[[ "${up}" == 4 ]]

ENDPOINT="http://127.0.0.1:${RUSTFS_PROXY_PORT}" "${here}/s3-smoke.sh"
echo "integration passed in $(( $(date +%s) - start ))s"
