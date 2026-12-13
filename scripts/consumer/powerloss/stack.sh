#!/usr/bin/env bash
# Bring the single-node consumer stack up on the machine that will lose power (run as root there), with the test relay,
# a chosen durability mode and a chosen container user. Meant for a throwaway VM.
#
#   stack.sh up   [--mode default|strict|relaxed|none] [--uid N] [--bind ADDR]
#   stack.sh down
#   stack.sh status
#
# Environment: PL_ROOT (checkout copy that holds .docker and scripts, default: two levels above this script's repo),
#   PL_STATE (state directory, default /var/lib/rustfsha-nt-pl), CONSUMER_PROJECT (default rustfsha-nt-pl).
# "default" sets nothing, which is what the profile ships. "strict" sets the value explicitly. The negative control
# is "none" (and "relaxed").
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=${PL_ROOT:-$(cd "$here/../../.." && pwd)}
state=${PL_STATE:-/var/lib/rustfsha-nt-pl}
project=${CONSUMER_PROJECT:-rustfsha-nt-pl}
cdir=$root/deploy/consumer
export CONSUMER_PROJECT=$project CONSUMER_NETWORK=$project-net CONSUMER_SECRETS_DIR=$state/secrets CONSUMER_BUCKET=${CONSUMER_BUCKET:-app-data}

die() { echo "error: $*" >&2; exit 1; }

compose() {
    local files=(-f "$cdir/compose.single.yaml" -f "$here/compose.relay.yaml")
    [ -z "${PL_DURABILITY_MODE:-}" ] || files+=(-f "$here/compose.durability.yaml")
    (cd "$cdir" && docker compose "${files[@]}" "$@")
}

cmd=${1:-}
shift || true
case $cmd in
    up)
        mode=default uid=10001 bind=""
        while [ $# -gt 0 ]; do
            case $1 in
                --mode) mode=$2; shift 2 ;;
                --uid) uid=$2; shift 2 ;;
                --bind) bind=$2; shift 2 ;;
                *) die "unknown option $1" ;;
            esac
        done
        [ "$(id -u)" -eq 0 ] || die "run as root"
        [ -n "$bind" ] || die "--bind ADDR is required (the address the relay publishes on)"
        case $mode in default) unset PL_DURABILITY_MODE ;; strict | relaxed | none) export PL_DURABILITY_MODE=$mode ;; *) die "bad mode $mode" ;; esac
        export CONSUMER_UID=$uid CONSUMER_GID=$uid PL_BIND=$bind
        mkdir -p "$state"
        if [ ! -e "$CONSUMER_SECRETS_DIR/root_access_key" ]; then "$root/scripts/consumer/gen-secrets.sh" --owner "$uid:$uid" "$CONSUMER_SECRETS_DIR"; fi
        # secret files must belong to the container user
        chown "$uid:$uid" "$CONSUMER_SECRETS_DIR"/*
        printf '%s\n' "$mode" > "$state/mode"
        printf '%s\n' "$uid" > "$state/uid"
        compose up -d
        for _ in $(seq 1 90); do
            [ "$(docker inspect -f '{{.State.Health.Status}}' "$project-rustfs-1" 2> /dev/null)" = healthy ] && break
            sleep 2
        done
        [ "$(docker inspect -f '{{.State.Health.Status}}' "$project-rustfs-1")" = healthy ] || die "node not healthy"
        # init (bucket, policy, user); the node may need a moment before it takes admin calls
        ok=0
        for _ in 1 2 3; do
            if compose run --rm init; then ok=1; break; fi
            sleep 5
        done
        [ "$ok" -eq 1 ] || die "init failed"
        echo "stack up: project=$project mode=$mode uid=$uid"
        ;;
    down)
        if [ -f "$state/uid" ]; then
            CONSUMER_UID=$(cat "$state/uid")
            export CONSUMER_UID CONSUMER_GID=$CONSUMER_UID
        fi
        PL_BIND=${PL_BIND:-127.0.0.1} compose down -v --remove-orphans
        rm -rf "$state"
        ;;
    status)
        docker ps -a --filter "label=com.docker.compose.project=$project" --format '{{.Names}} {{.Status}}'
        ;;
    *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
