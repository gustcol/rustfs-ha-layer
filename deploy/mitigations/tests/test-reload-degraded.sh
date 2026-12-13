#!/usr/bin/env bash
# Reload HAProxy while write quorum is lost. The server states, including the canary's "down" for the
# write backend, must survive the reload: PUT must keep getting the immediate 503 from HAProxy and must
# never reach RustFS in between.
#
#   COMPOSE_FILES="-f docker-compose.mitigated.yaml ..." MITIG_PROJECT=... MITIG_NETWORK=... \
#   MITIG_SECRETS_DIR=... tests/test-reload-degraded.sh [RELOADS]
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
project=${MITIG_PROJECT:?}
net=${MITIG_NETWORK:?}
secrets=${MITIG_SECRETS_DIR:?}
n=${1:-5}
# shellcheck disable=SC2059  # the format comes from the environment on purpose
node_name() { printf "${MITIG_NODE_FMT:-%s-node%s-1}" "$project" "$1"; }
tool() { "$here/run-tool.sh" "$net" "$secrets" "$@"; }

docker kill "$(node_name 2)" "$(node_name 3)" >/dev/null
sleep 30
echo "steady, two nodes down: $(tool ops)"
log=$(mktemp)
tool watch --seconds $((n * 5 + 10)) --interval 0.2 >"$log" 2>&1 &
watcher=$!
sleep 4
for _ in $(seq 1 "$n"); do
  (cd "$root" && scripts/haproxy-reload.sh >/dev/null)
  sleep 3
done
wait "$watcher" || true
echo "states seen while reloading $n times (two nodes down):"
sed 's/^[0-9.]* /  /' "$log"
rm -f "$log"
docker start "$(node_name 2)" "$(node_name 3)" >/dev/null
