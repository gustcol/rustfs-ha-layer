#!/usr/bin/env bash
# Shared helpers for the hardening scripts. Source it, do not run it.
# shellcheck shell=bash

HARDENING_SCRIPTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$HARDENING_SCRIPTS_DIR/../.." && pwd)
export HARDENING_SCRIPTS_DIR REPO_ROOT

die() {
    echo "error: $*" >&2
    exit 1
}

need() {
    local c
    for c in "$@"; do
        command -v "$c" > /dev/null 2>&1 || die "missing required command: $c"
    done
}

# load_client_env <secrets dir>: sets S3_ACCESS_KEY, S3_SECRET_KEY and STATS_PASSWORD
# without echoing them. Reads <dir>/client.env.
load_client_env() {
    local f="$1/client.env"
    [ -r "$f" ] || die "cannot read $f (run gen-secrets.sh first)"
    set -a
    # shellcheck source=/dev/null
    . "$f"
    set +a
}

# Print a compose project's containers, one name per line (running or not).
project_containers() {
    docker ps -a --filter "label=com.docker.compose.project=$1" --format '{{.Names}}' | sort
}

# Container name of a service in a project (first match).
service_container() {
    docker ps -a \
        --filter "label=com.docker.compose.project=$1" \
        --filter "label=com.docker.compose.service=$2" \
        --format '{{.Names}}' | head -n 1
}

wait_healthy() {
    # wait_healthy <container> <timeout seconds>
    local c=$1 t=${2:-180} s
    local end=$((SECONDS + t))
    while [ "$SECONDS" -lt "$end" ]; do
        s=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$c" 2> /dev/null || echo missing)
        [ "$s" = healthy ] && return 0
        sleep 2
    done
    echo "timeout waiting for $c (last status: $s)" >&2
    return 1
}

# free_port [start]: print a TCP port at or above start that nothing listens on.
free_port() {
    local p=${1:-18400}
    while ss -ltnH 2> /dev/null | awk '{print $4}' | grep -Eq "[:.]${p}\$"; do
        p=$((p + 1))
    done
    echo "$p"
}
