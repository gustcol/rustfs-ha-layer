#!/usr/bin/env bash
# Shared helpers for the consumer scripts. Source this file; it does not run anything.
#
# Needs only Docker. Test tools run as throwaway containers on the storage network, with the
# credential files bind-mounted read-only. Pinned images below can be overridden by environment.
# shellcheck shell=bash

CONSUMER_NODE_IMAGE=${CONSUMER_NODE_IMAGE:-node:22-bookworm-slim@sha256:bb1bfa8eeb0ecbb463fc52f1b689d147b73f53cc57ab6cf0d22eb27504e27070}
CONSUMER_PYTHON_IMAGE=${CONSUMER_PYTHON_IMAGE:-python:3.12-alpine@sha256:bc21b0346f531d55bcf3759f1f03df668fa0f0ba6bb1f5fa50f395f9dd680ea7}
CONSUMER_RCLONE_IMAGE=${CONSUMER_RCLONE_IMAGE:-rclone/rclone:1.76.1@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134}
# User the stack and the tool containers run as; it must own the data volume and the secret files.
CONSUMER_UID=${CONSUMER_UID:-10001}
CONSUMER_GID=${CONSUMER_GID:-10001}
CONSUMER_SDK_VOLUME=${CONSUMER_SDK_VOLUME:-rustfsha-consumer-sdk-modules}

CONSUMER_SCRIPTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONSUMER_COMPOSE_DIR=${CONSUMER_COMPOSE_DIR:-$CONSUMER_SCRIPTS/../../deploy/consumer}
CONSUMER_INIT_DIR=${CONSUMER_INIT_DIR:-$CONSUMER_COMPOSE_DIR/init}

die() { echo "error: $*" >&2; exit 1; }
need() { command -v "$1" > /dev/null 2>&1 || die "missing command: $1"; }

# Docker options common to every throwaway tool container: non-root, no capabilities, read-only root.
tool_opts() {
    printf '%s\n' --rm --pull never --user "$CONSUMER_UID:$CONSUMER_GID" --cap-drop ALL --security-opt no-new-privileges:true \
        --read-only --tmpfs /tmp:rw,noexec,nosuid,size=256m --memory 1g --cpus 2 --pids-limit 512
}

# run_py <network> <script.py> [args...]  - run a Python script (stdlib only) with s3admin.py importable.
# Extra docker options go in $PY_DOCKER_OPTS (array); extra environment in $PY_ENV (array of -e k=v).
run_py() {
    local net=$1 script=$2
    shift 2
    local opts=()
    mapfile -t opts < <(tool_opts)
    docker run "${opts[@]}" --network "$net" -e PYTHONDONTWRITEBYTECODE=1 \
        "${PY_ENV[@]}" "${PY_DOCKER_OPTS[@]}" \
        -v "$CONSUMER_INIT_DIR:/init:ro" -v "$script:/tool/$(basename "$script"):ro" \
        "$CONSUMER_PYTHON_IMAGE" python -I -B "/tool/$(basename "$script")" "$@"
}

# sdk_prepare: install the pinned SDK into a named volume once (needs the registry; uses the default bridge).
sdk_prepare() {
    local src=$CONSUMER_SCRIPTS/sdk
    if docker run --rm --pull never -v "$CONSUMER_SDK_VOLUME:/app:ro" -v "$src:/src:ro" "$CONSUMER_NODE_IMAGE" \
        sh -c 'cmp -s /src/package-lock.json /app/package-lock.json && cmp -s /src/battery.mjs /app/battery.mjs && [ -d /app/node_modules/@aws-sdk/client-s3 ]' > /dev/null 2>&1; then
        return 0
    fi
    docker run --rm --pull never -v "$CONSUMER_SDK_VOLUME:/app" -v "$src:/src:ro" -w /app "$CONSUMER_NODE_IMAGE" \
        sh -c 'cp /src/package.json /src/package-lock.json /src/*.mjs /app/ && npm ci --ignore-scripts --no-audit --no-fund 2>&1 | tail -2' > /dev/null
}

# run_node <network> <script.mjs> - run one script from the SDK volume on the storage network.
# Environment for the script goes in $NODE_ENV (array of -e k=v), mounts in $NODE_DOCKER_OPTS.
run_node() {
    local net=$1 script=$2
    shift 2
    local opts=()
    mapfile -t opts < <(tool_opts)
    docker run "${opts[@]}" --network "$net" -v "$CONSUMER_SDK_VOLUME:/app:ro" -w /app \
        "${NODE_ENV[@]}" "${NODE_DOCKER_OPTS[@]}" "$CONSUMER_NODE_IMAGE" node "$script" "$@"
}

# shared_dir <dir>: a scratch directory the tool containers (CONSUMER_UID, default 10001) can write. As root it is owned by that uid
# with mode 0700; otherwise it stays mode 0777 inside whatever private parent you chose. It never holds credentials.
shared_dir() {
    mkdir -p "$1"
    if [ "$(id -u)" -eq 0 ]; then chown "$CONSUMER_UID:$CONSUMER_GID" "$1" && chmod 700 "$1"; else chmod 777 "$1"; fi
}

# shared_file <file>: same for a file the tool containers write (an empty log, say).
shared_file() {
    if [ "$(id -u)" -eq 0 ]; then chown "$CONSUMER_UID:$CONSUMER_GID" "$1" && chmod 600 "$1"; else chmod 666 "$1"; fi
}
