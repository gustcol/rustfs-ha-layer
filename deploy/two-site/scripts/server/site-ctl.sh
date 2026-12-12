#!/usr/bin/env bash
# Runs ON a server. Controls the one RustFS container of this site.
#   site-ctl.sh SITE up|down|stop|start|kill|status|logs|wipe-data
set -euo pipefail

site=${1:?site}
action=${2:?action}
home=${TWOSITE_HOME:?TWOSITE_HOME}
compose=("$home/compose/compose.site-$site.yml")
c="rustfsha-twosite-$site"

dc() {
  docker compose -p rustfsha-twosite -f "${compose[0]}" --env-file "$home/etc/site.env" "$@"
}

wait_healthy() {
  local st=none
  for _ in $(seq 1 90); do
    st=$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null || echo none)
    [ "$st" = healthy ] && return 0
    sleep 1
  done
  echo "container $c not healthy after 90s (state: $st)" >&2
  return 1
}

case "$action" in
  up) dc up -d && wait_healthy ;;
  down) dc down -v --remove-orphans ;;
  stop) docker stop -t 30 "$c" ;;
  start) docker start "$c" && wait_healthy ;;
  kill) docker kill "$c" ;;
  status) docker inspect -f '{{.State.Status}} {{.State.Health.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}' "$c" ;;
  logs) docker logs "${LOG_ARGS:---tail=200}" "$c" 2>&1 ;;
  *) echo "unknown action $action" >&2; exit 2 ;;
esac
