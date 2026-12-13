#!/usr/bin/env bash
# Stop 1, 2 and 3 of the 4 nodes in turn and record what a client sees through HAProxy: PUT, GET of an
# existing object and DELETE, polled every 0.25 s, with the time of every change relative to the stop.
# Times are seconds from the moment the nodes were killed. Run it against a running stack (mitigated or baseline arm). Output goes to stdout.
#
#   MITIG_PROJECT=... MITIG_NETWORK=... MITIG_SECRETS_DIR=... tests/test-write-quorum.sh [STOPPED_COUNTS...]
#
# The nodes are killed with "docker kill" (a crash) and started again 30 s later.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
project=${MITIG_PROJECT:?}
net=${MITIG_NETWORK:?}
secrets=${MITIG_SECRETS_DIR:?}
counts=("$@")
[ ${#counts[@]} -gt 0 ] || counts=(1 2 3)
hold=${HOLD_SECONDS:-30}
pre=${PRE_SECONDS:-6}
post=${POST_SECONDS:-30}

# Container name of node N. The encrypted stack names them <project>-node<N>: MITIG_NODE_FMT='%s-node%s'.
# shellcheck disable=SC2059  # the format comes from the environment on purpose
node_name() { printf "${MITIG_NODE_FMT:-%s-node%s-1}" "$project" "$1"; }
tool() { "$here/run-tool.sh" "$net" "$secrets" "$@"; }
now() { date +%s.%N; }

wait_steady() {
  # three clean rounds in a row
  local ok=0 line
  for _ in $(seq 1 90); do
    line=$(tool ops --prefix steady- 2>&1 || true)
    if [[ $line == "PUT 200"* && $line == *"GET 200"* && $line == *"DELETE 204"* ]]; then
      ok=$((ok + 1)); [ "$ok" -ge 3 ] && return 0
    else
      ok=0
    fi
    sleep 2
  done
  echo "stack did not become steady: $line" >&2
  return 1
}

for k in "${counts[@]}"; do
  echo "=== $k node(s) stopped ==="
  for n in 0 1 2 3; do docker start "$(node_name "$n")" >/dev/null 2>&1 || true; done
  wait_steady
  total=$((pre + hold + post))
  log=$(mktemp)
  tool watch --seconds "$total" --interval 0.25 --timeout 12 >"$log" 2>&1 &
  watcher=$!
  sleep "$pre"
  victims=()
  for i in $(seq 1 "$k"); do victims+=("$(node_name $((4 - i)))"); done
  t_stop=$(now)
  docker kill "${victims[@]}" >/dev/null
  sleep "$hold"
  t_start=$(now)
  docker start "${victims[@]}" >/dev/null
  wait "$watcher" || true
  echo "killed ${victims[*]} at t=0; started again at t=$(echo "$t_start - $t_stop" | bc -l | cut -c1-5)s"
  awk -v t0="$t_stop" -v t1="$t_start" '
    $1 == "SUMMARY" { if ($2 > 0) printf "  SUMMARY first PUT failure t%+.1fs, last t%+.1fs (restart at t%+.1fs); ", $2 - t0, $3 - t0, t1 - t0
                      else printf "  SUMMARY no PUT failed; "
                      for (i = 4; i <= NF; i++) printf "%s ", $i
                      print ""; next }
    $1 ~ /^[0-9]+[.][0-9]+$/ { $1 = sprintf("  t%+7.2fs", $1 - t0) }
    { print }' "$log"
  rm -f "$log"
done
