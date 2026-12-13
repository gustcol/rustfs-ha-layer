#!/usr/bin/env bash
# shellcheck disable=SC2029  # expanding the remote directory name on the client side is intended
# Shared helpers for the two-site test scripts. Source this file; do not run it.
#
# Required environment:
#   HOST_A, HOST_B   ssh destinations of the two servers (site A is also the test driver)
#   LAN_IP_A, LAN_IP_B   LAN addresses the S3 ports are published on
# Optional:
#   REMOTE_DIR       working directory name under $HOME on both servers (default rustfsha-twosite)
#   RELAY_GW         bridge gateway address of the test network (default 172.30.200.1)
#   RESULTS_LOCAL    where evidence files are written on this machine (default ./results)

: "${HOST_A:?set HOST_A}"
: "${HOST_B:?set HOST_B}"
REMOTE_DIR=${REMOTE_DIR:-rustfsha-twosite}
RELAY_GW=${RELAY_GW:-172.30.200.1}
S3_PORT=${S3_PORT:-39400}
RELAY_PORT_A=${RELAY_PORT_A:-39421} # on A's host: forwards to B
RELAY_PORT_B=${RELAY_PORT_B:-39422} # on B's host: forwards to A
BUCKET=${BUCKET:-twosite}
RESULTS_LOCAL=${RESULTS_LOCAL:-./results}
mkdir -p "$RESULTS_LOCAL"

SSH_OPTS=(-o BatchMode=yes -o ControlMaster=auto -o "ControlPath=${TMPDIR:-/tmp}/twosite-cm-%C"
  -o ControlPersist=600 -o ConnectTimeout=15 -o ServerAliveInterval=15)

now() { python3 -c 'import time; print("%.6f" % time.time())'; }

log() {
  printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "$RESULTS_LOCAL/run.log" >&2
}

# remote HOST cmd args...  (arguments are shell-quoted, cwd is the remote work dir)
remote() {
  local host=$1 cmd
  shift
  cmd=$(printf '%q ' "$@")
  ssh "${SSH_OPTS[@]}" "$host" "cd \"\$HOME/$REMOTE_DIR\" && export TWOSITE_HOME=\"\$HOME/$REMOTE_DIR\" PYTHONPATH=\"\$HOME/$REMOTE_DIR/scripts\" && $cmd"
}
ra() { remote "$HOST_A" "$@"; }
rb() { remote "$HOST_B" "$@"; }

# s3 SITE args...: run the S3 client on host A against SITE's endpoint
s3() {
  local site=$1
  shift
  ra python3 scripts/s3tool.py "$1" --site "$site" "${@:2}"
}

# json_get FIELD (reads JSON on stdin)
json_get() {
  python3 -c 'import json,sys; d=json.load(sys.stdin); v=d
for k in sys.argv[1].split("."):
    v=v[k] if isinstance(v,dict) else v[int(k)]
print(v if not isinstance(v,(dict,list)) else json.dumps(v))' "$1"
}

# Wait until COMMAND (run on this machine) succeeds, or fail after TIMEOUT seconds.
wait_for() {
  local timeout=$1 interval=$2
  shift 2
  local end=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$end" ]; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep "$interval"
  done
  return 1
}

site_ctl() { # SITE action
  local site=$1
  shift
  if [ "$site" = a ]; then ra scripts/server/site-ctl.sh a "$@"; else rb scripts/server/site-ctl.sh b "$@"; fi
}
relay_ctl() { # SITE action
  local site=$1
  shift
  if [ "$site" = a ]; then ra scripts/server/relay-ctl.sh "$@"; else rb scripts/server/relay-ctl.sh "$@"; fi
}
