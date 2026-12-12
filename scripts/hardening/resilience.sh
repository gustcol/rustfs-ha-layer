#!/usr/bin/env bash
# Restart every container once, then (distributed layout) kill one RustFS node and check
# the cluster keeps serving through HAProxy.
#
#   resilience.sh -p <compose project> -e <host:port> -s <secrets dir> [--no-kill]
#
# After each restart the script waits for "healthy", checks the container still has a
# read-only root filesystem and a non-root user, and reads a canary object back through
# HAProxy. The kill step stops node2 with SIGKILL, writes and reads new objects while it is
# down, starts it again and reads everything back. Exit status 1 if any step fails.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker mc sha256sum

project=""
endpoint=""
secrets=""
kill_node=1
while [ $# -gt 0 ]; do
    case "$1" in
        -p) project=$2; shift 2 ;;
        -e) endpoint=$2; shift 2 ;;
        -s) secrets=$2; shift 2 ;;
        --no-kill) kill_node=0; shift ;;
        -h | --help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -n "$project" ] && [ -n "$endpoint" ] && [ -n "$secrets" ] || die "-p, -e and -s are required"
load_client_env "$secrets"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export MC_HOST_hard="http://${S3_ACCESS_KEY}:${S3_SECRET_KEY}@${endpoint}"
mcq() { mc --config-dir "$work/mc" --no-color --quiet "$@"; }
bucket="resil-$(date +%s)-$RANDOM"
fails=0
ok() { printf 'PASS  %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fails=$((fails + 1)); }

# retry <seconds> <command...>: run until it succeeds or the time is up.
retry() {
    local t=$1 end
    shift
    end=$((SECONDS + t))
    until "$@" > /dev/null 2>&1; do
        [ "$SECONDS" -lt "$end" ] || return 1
        sleep 2
    done
}

dd if=/dev/urandom of="$work/canary" bs=1024 count=64 status=none
mcq mb "hard/$bucket" > /dev/null
mcq cp "$work/canary" "hard/$bucket/canary" > /dev/null
canary_sum=$(sha256sum < "$work/canary" | cut -d' ' -f1)

canary_ok() {
    mcq cp "hard/$bucket/canary" "$work/canary.back" && [ "$(sha256sum < "$work/canary.back" | cut -d' ' -f1)" = "$canary_sum" ]
}

# 1. restart each long-running container once
mapfile -t all < <(project_containers "$project")
for c in "${all[@]}"; do
    svc=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c")
    case "$svc" in init-perms | volume-permission-helper) continue ;; esac
    docker restart "$c" > /dev/null
    if wait_healthy "$c" 240; then ok "$svc restarted, healthy again"; else bad "$svc did not become healthy"; continue; fi
    ro=$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$c")
    uid=$(docker exec "$c" id -u)
    if [ "$ro" = true ] && [ "$uid" != 0 ]; then ok "$svc after restart: read-only root, uid $uid"; else bad "$svc after restart: readonly=$ro uid=$uid"; fi
    if retry 90 canary_ok; then ok "canary object readable after restarting $svc"; else bad "canary object unreadable after restarting $svc"; fi
done

# 2. kill one node
if [ "$kill_node" = 1 ]; then
    victim=$(service_container "$project" node2)
    if [ -z "$victim" ]; then
        echo "SKIP  no node2 in this project (single layout), kill test not applicable"
    else
        docker kill "$victim" > /dev/null
        sleep 8 # two failed HAProxy health checks at 2 s each, plus margin
        up=$(docker ps --filter "id=$(docker inspect -f '{{.Id}}' "$victim")" --format '{{.Names}}' | wc -l)
        if [ "$up" = 0 ]; then ok "node2 is down (SIGKILL)"; else bad "node2 still running"; fi
        if retry 60 canary_ok; then ok "canary readable with node2 down"; else bad "canary unreadable with node2 down"; fi
        wrote=0
        for i in 1 2 3 4 5; do
            dd if=/dev/urandom of="$work/o$i" bs=1024 count=256 status=none
            if retry 30 mcq cp "$work/o$i" "hard/$bucket/o$i"; then wrote=$((wrote + 1)); fi
        done
        if [ "$wrote" = 5 ]; then ok "5 of 5 writes succeeded with node2 down"; else bad "only $wrote of 5 writes succeeded with node2 down"; fi
        docker start "$victim" > /dev/null
        if wait_healthy "$victim" 240; then ok "node2 started again, healthy"; else bad "node2 not healthy after start"; fi
        good=0
        for i in 1 2 3 4 5; do
            if retry 60 mcq cp "hard/$bucket/o$i" "$work/o$i.back" && [ "$(sha256sum < "$work/o$i" | cut -d' ' -f1)" = "$(sha256sum < "$work/o$i.back" | cut -d' ' -f1)" ]; then good=$((good + 1)); fi
        done
        if [ "$good" = 5 ]; then ok "objects written during the outage read back intact after node2 returned"; else bad "$good of 5 outage objects read back intact"; fi
    fi
fi

mcq rb --force "hard/$bucket" > /dev/null 2>&1 || true
if [ "$fails" -gt 0 ]; then
    echo "RESILIENCE: FAIL ($fails steps)"
    exit 1
fi
echo "RESILIENCE: PASS"
