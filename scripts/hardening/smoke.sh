#!/usr/bin/env bash
# S3 smoke test through HAProxy: put, get, delete, a 100 MB multipart upload and a listing.
#
#   smoke.sh -e <host:port> -s <secrets dir> [-p <compose project>] [-m <size in MB>]
#
# Uses the MinIO client (mc) against the published HAProxy port. Credentials are read from
# <secrets dir>/client.env and passed to mc through its environment only. With -p the
# script also counts multipart requests in HAProxy's access log to show the large upload
# really went through the multipart API. Exit status 1 if any step fails.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need mc sha256sum dd

endpoint=""
secrets=""
project=""
size_mb=100
while [ $# -gt 0 ]; do
    case "$1" in
        -e) endpoint=$2; shift 2 ;;
        -s) secrets=$2; shift 2 ;;
        -p) project=$2; shift 2 ;;
        -m) size_mb=$2; shift 2 ;;
        -h | --help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -n "$endpoint" ] && [ -n "$secrets" ] || die "-e and -s are required"
load_client_env "$secrets"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# SMOKE_SCHEME=https and SMOKE_CA=<ca file> test a TLS endpoint (the encrypted stacks).
scheme=${SMOKE_SCHEME:-http}
if [ -n "${SMOKE_CA:-}" ]; then mkdir -p "$work/mc/certs/CAs" && cp "$SMOKE_CA" "$work/mc/certs/CAs/ca.crt"; fi
export MC_HOST_hard="${scheme}://${S3_ACCESS_KEY}:${S3_SECRET_KEY}@${endpoint}"
mcq() { mc --config-dir "$work/mc" --no-color --quiet "$@"; }
bucket="smoke-$(date +%s)-$RANDOM"

fails=0
step() {
    local name=$1
    shift
    if "$@" > "$work/step.log" 2>&1; then
        printf 'PASS  %s\n' "$name"
    else
        printf 'FAIL  %s\n' "$name"
        sed 's/^/      /' "$work/step.log" | head -5
        fails=$((fails + 1))
    fi
}

same() { [ "$(sha256sum < "$1" | cut -d' ' -f1)" = "$(sha256sum < "$2" | cut -d' ' -f1)" ]; }

dd if=/dev/urandom of="$work/small" bs=1024 count=4 status=none
dd if=/dev/urandom of="$work/big" bs=1048576 count="$size_mb" status=none

step "create bucket" mcq mb "hard/$bucket"
step "put 4 KiB object" mcq cp "$work/small" "hard/$bucket/small"
step "get 4 KiB object" mcq cp "hard/$bucket/small" "$work/small.back"
step "downloaded copy equals original" same "$work/small" "$work/small.back"
step "delete object" mcq rm "hard/$bucket/small"
step "deleted object is gone" bash -c "! mc --config-dir '$work/mc' --no-color --quiet stat 'hard/$bucket/small'"

before=0
if [ -n "$project" ]; then
    hp=$(service_container "$project" haproxy)
    before=$(docker logs "$hp" 2>&1 | grep -c 'partNumber=' || true)
fi
step "put ${size_mb} MB object" mcq cp "$work/big" "hard/$bucket/big"
step "get ${size_mb} MB object" mcq cp "hard/$bucket/big" "$work/big.back"
step "large object checksum matches" same "$work/big" "$work/big.back"
if [ -n "$project" ]; then
    after=$(docker logs "$hp" 2>&1 | grep -c 'partNumber=' || true)
    if [ "$after" -gt "$before" ]; then
        printf 'PASS  multipart API used (%s part requests seen in the HAProxy log)\n' "$((after - before))"
    else
        printf 'FAIL  no multipart part requests seen in the HAProxy log\n'
        fails=$((fails + 1))
    fi
fi
step "list shows the object" bash -c "mc --config-dir '$work/mc' --no-color --quiet ls 'hard/$bucket' | grep -q big"
step "recursive list count is 1" bash -c "[ \"\$(mc --config-dir '$work/mc' --no-color --quiet ls --recursive 'hard/$bucket' | wc -l)\" -eq 1 ]"
step "remove bucket" mcq rb --force "hard/$bucket"

if [ "$fails" -gt 0 ]; then
    echo "SMOKE: FAIL ($fails steps)"
    exit 1
fi
echo "SMOKE: PASS"
