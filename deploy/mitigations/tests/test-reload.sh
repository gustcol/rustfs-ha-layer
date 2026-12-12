#!/usr/bin/env bash
# Count failed requests while HAProxy is reloaded N times under load.
#
#   RELOAD_SLEEP=seconds between reloads (default 1)
#   ARM=baseline|mitigated MITIG_PROJECT=... MITIG_NETWORK=... MITIG_SECRETS_DIR=... \
#     COMPOSE_FILES="-f ..." tests/test-reload.sh [N] [keepalive]
#
# baseline:  SIGUSR2 to the HAProxy master (what "docker kill -s USR2" does), original configuration.
# mitigated: scripts/haproxy-reload.sh (check, save server state, reload through the master socket).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
arm=${ARM:?ARM=baseline|mitigated}
project=${MITIG_PROJECT:?}
net=${MITIG_NETWORK:?}
secrets=${MITIG_SECRETS_DIR:?}
n=${1:-20}
mode=${2:-}
threads=${LOAD_THREADS:-16}
pause=${RELOAD_SLEEP:-1}
duration=$((n * (pause + 4) + 20))

extra=()
[ "$mode" = keepalive ] && extra=(--keepalive)

reload_once() {
  case $arm in
    baseline) docker kill -s USR2 "${project}-haproxy-1" >/dev/null ;;
    mitigated) (cd "$here/.." && scripts/haproxy-reload.sh >/dev/null) ;;
    *) echo "bad ARM" >&2; exit 2 ;;
  esac
}

"$here/run-tool.sh" "$net" "$secrets" ops >/dev/null
echo "arm=$arm reloads=$n mode=${mode:-new-connection-per-request} threads=$threads"
"$here/run-tool.sh" "$net" "$secrets" load --seconds "$duration" --threads "$threads" --writes 30 --table "${extra[@]}" &
loader=$!
sleep 6
began=$(date +%s.%N)
for _ in $(seq 1 "$n"); do
  reload_once
  sleep "$pause"
done
echo "$n reloads took $(echo "$(date +%s.%N) - $began" | bc -l | cut -c1-5)s"
wait "$loader"
