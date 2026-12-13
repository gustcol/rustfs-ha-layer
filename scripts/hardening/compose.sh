#!/usr/bin/env bash
# Run docker compose for one of the layer's stacks with the hardening override applied.
#
#   compose.sh [--baseline | --baseline-root] <distributed|single> <docker compose arguments...>
#
# Examples:
#   RUSTFS_SECRETS_DIR=$HOME/rustfs-secrets compose.sh distributed up -d
#   RUSTFS_SECRETS_DIR=... RUSTFS_PROJECT_NAME=demo compose.sh single ps
#   RUSTFS_SECRETS_DIR=... compose.sh --baseline distributed up -d    # the unhardened base file
#
# Environment:
#   RUSTFS_SECRETS_DIR     required, a directory made by gen-secrets.sh
#   RUSTFS_PROJECT_NAME    compose project name (default rustfs-hardened-<layout>)
#   RUSTFS_BIND_ADDR, RUSTFS_PROXY_PORT, RUSTFS_IMAGE   as in the base files
#   RUSTFS_UNSAFE_BYPASS_DISK_CHECK   true on hosts where the data volumes share one device
#   RUSTFS_APPARMOR_PROFILE  name of a loaded AppArmor profile to use instead of docker-default
#                          (see apparmor-profile.sh; only for hosts where docker-default blocks unix sockets)
#
# The distributed base file refuses to load unless RUSTFS_ACCESS_KEY, RUSTFS_SECRET_KEY and
# HAPROXY_STATS_PASSWORD are set (the ":?" interpolation). In hardened mode this script sets
# them to a placeholder so the file loads; the override removes them from the containers
# and delivers the real values as files. With --baseline the real values are exported,
# which reproduces the base stack for comparison. --baseline-root also runs the nodes as root, like the layer's earlier stack. --baseline is not available for the
# single layout, whose base file hard-codes its credentials.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"

baseline=0
baseline_root=0
case "${1:-}" in
    -h | --help | "") sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --baseline) baseline=1; shift ;;
    --baseline-root) baseline=1; baseline_root=1; shift ;;
esac

layout=${1:-}
[ -n "$layout" ] || die "layout required: distributed or single"
shift

: "${RUSTFS_SECRETS_DIR:?set RUSTFS_SECRETS_DIR to a directory made by gen-secrets.sh}"
[ -r "$RUSTFS_SECRETS_DIR/rustfs_access_key" ] || die "no secret files in $RUSTFS_SECRETS_DIR"
export RUSTFS_SECRETS_DIR
# IAM master key of the base stacks: the file and its group id (the wrapper entrypoint reads it through group_add).
if [ -f "$RUSTFS_SECRETS_DIR/iam_master_key" ]; then
    RUSTFS_IAM_MASTER_KEY_FILE="$RUSTFS_SECRETS_DIR/iam_master_key"
    RUSTFS_IAM_KEY_GID=$(stat -c %g "$RUSTFS_IAM_MASTER_KEY_FILE" 2> /dev/null || stat -f %g "$RUSTFS_IAM_MASTER_KEY_FILE")
    export RUSTFS_IAM_MASTER_KEY_FILE RUSTFS_IAM_KEY_GID
fi
export RUSTFS_PROJECT_NAME="${RUSTFS_PROJECT_NAME:-rustfs-hardened-$layout}"

case "$layout" in
    distributed)
        cd "$REPO_ROOT/deploy/compose"
        files=(-f distributed.yaml)
        override=../hardening/docker-compose.hardening.distributed.yaml
        if [ "$baseline" = 1 ]; then
            RUSTFS_ACCESS_KEY=$(cat "$RUSTFS_SECRETS_DIR/rustfs_access_key")
            RUSTFS_SECRET_KEY=$(cat "$RUSTFS_SECRETS_DIR/rustfs_secret_key")
            HAPROXY_STATS_PASSWORD=$(cat "$RUSTFS_SECRETS_DIR/haproxy_stats_password")
        else
            RUSTFS_ACCESS_KEY=placeholder-not-used
            RUSTFS_SECRET_KEY=placeholder-not-used
            HAPROXY_STATS_PASSWORD=placeholder-not-used
        fi
        export RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY HAPROXY_STATS_PASSWORD
        ;;
    single)
        [ "$baseline" = 0 ] || die "--baseline is only available for the distributed layout"
        cd "$REPO_ROOT"
        files=(-f docker-compose-simple.yml)
        override=deploy/hardening/docker-compose.hardening.single.yaml
        ;;
    *) die "unknown layout: $layout" ;;
esac

if [ "$baseline" = 0 ]; then
    files+=(-f "$override")
fi
if [ "$baseline_root" = 1 ]; then
    files+=(-f ../hardening/docker-compose.baseline.root.yaml)
fi
if [ -n "${RUSTFS_APPARMOR_PROFILE:-}" ]; then
    if [ "$baseline" = 1 ]; then
        files+=(-f ../hardening/docker-compose.baseline.apparmor.yaml)
    elif [ "$layout" = distributed ]; then
        files+=(-f ../hardening/docker-compose.hardening.apparmor.distributed.yaml)
    else
        files+=(-f deploy/hardening/docker-compose.hardening.apparmor.single.yaml)
    fi
fi

exec docker compose -p "$RUSTFS_PROJECT_NAME" "${files[@]}" "$@"
