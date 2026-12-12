#!/usr/bin/env bash
# Runs ON a server. Starts or stops the plain TCP relay that forms the link
# from this site's container to the other site's TLS endpoint.
#   relay-ctl.sh start|stop|status
# Reads $TWOSITE_HOME/etc/relay.env: LISTEN_HOST LISTEN_PORT TARGET_HOST TARGET_PORT
set -euo pipefail

home=${TWOSITE_HOME:?TWOSITE_HOME}
pidfile="$home/run/relay.pid"
logfile="$home/run/relay.log"
action=${1:?start|stop|status}

is_ours() {
  local pid=$1
  [ -r "/proc/$pid/cmdline" ] && [[ "$(tr '\0' ' ' <"/proc/$pid/cmdline")" == *relay.py* ]]
}

case "$action" in
  start)
    if [ -f "$pidfile" ] && is_ours "$(cat "$pidfile")"; then
      echo "relay already running (pid $(cat "$pidfile"))"
      exit 0
    fi
    # shellcheck disable=SC1091
    . "$home/etc/relay.env"
    # the script text is passed with -c so an unprivileged user need not read the work directory
    cmd=(python3 -c "$(cat "$home/scripts/relay.py")" "$LISTEN_HOST" "$LISTEN_PORT" "$TARGET_HOST" "$TARGET_PORT")
    if [ "$(id -u)" = 0 ] && command -v setpriv >/dev/null; then
      cmd=(setpriv --reuid=65534 --regid=65534 --clear-groups "${cmd[@]}")
    fi
    nohup "${cmd[@]}" >>"$logfile" 2>&1 &
    echo $! >"$pidfile"
    sleep 0.5
    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then
      echo "relay started"
    else
      rm -f "$pidfile"
      echo "relay failed to start, see $logfile" >&2
      exit 1
    fi
    ;;
  stop)
    if [ -f "$pidfile" ]; then
      pid=$(cat "$pidfile")
      if is_ours "$pid"; then
        kill "$pid"
        for _ in $(seq 1 20); do
          kill -0 "$pid" 2>/dev/null || break
          sleep 0.1
        done
        kill -9 "$pid" 2>/dev/null || true
      fi
      rm -f "$pidfile"
    fi
    echo "relay stopped"
    ;;
  status)
    if [ -f "$pidfile" ] && is_ours "$(cat "$pidfile")"; then echo running; else echo stopped; fi
    ;;
  *) echo "unknown action" >&2; exit 2 ;;
esac
