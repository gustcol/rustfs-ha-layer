#!/usr/bin/env bash
# Starts the encrypted distributed stack (branch `encryption-layer`, OpenBao Transit, TLS on every hop)
# with the hardening override, then audits it and runs the S3 smoke test over TLS.
#
#   encryption-test.sh -s <encryption directory> -d <scratch dir> [-x <name prefix>] [--keep]
#
# <encryption directory> is deploy/encryption of the other branch. It is only read: the
# script copies it to <scratch dir>, copies the override next to it, patches the copy of stack.sh
# so that `docker compose` also gets the override, and skips the two helper steps of `stack.sh up`
# that need the pq verification images. Everything runs under the project name <prefix>-enc-dist
# and is removed at the end (stack.sh destroy, then the scratch dir).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"
need docker openssl python3 mc

src=""
work=""
prefix=rustfsha-hard
keep=0
while [ $# -gt 0 ]; do
    case "$1" in
        -s) src=$2; shift 2 ;;
        -d) work=$2; shift 2 ;;
        -x) prefix=$2; shift 2 ;;
        --keep) keep=1; shift ;;
        -h | --help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -d "$src" ] && [ -n "$work" ] || die "-s <encryption dir> and -d <scratch dir> are required"
rm -rf "$work"
mkdir -p "$work"
(cd "$src" && tar cf - --exclude=certs --exclude=secrets --exclude=.env --exclude=.stack-state .) | (cd "$work" && tar xf -)
cp "$REPO_ROOT/deploy/hardening/encryption/docker-compose.hardening.distributed.yml" "$work/docker-compose.hardening.yml"
cd "$work"
sed -i -e 's|-f docker-compose.openbao.yml)|-f docker-compose.openbao.yml -f docker-compose.hardening.yml)|' \
    -e '/^  cmd_reader_user >\/dev\/null$/d' stack.sh
grep -q docker-compose.hardening.yml stack.sh || die "could not patch stack.sh"

./stack.sh init > /dev/null
sed -i -e "s/^ENC_PROJECT_BASE=.*/ENC_PROJECT_BASE=$prefix-enc/" .env
proj="$prefix-enc-dist"
# The override mounts the HAProxy stats password as a file. secrets/ is mode 700; the file is readable
# for the container user, as in the other overrides.
# shellcheck disable=SC1091
( . ./.env; umask 022; printf '%s' "$HAPROXY_STATS_PASSWORD" > secrets/hard-stats-password )

cleanup() {
    if [ "$keep" = 0 ]; then
        ./stack.sh destroy distributed > /dev/null 2>&1 || true
        cd / && rm -rf "$work"
    fi
}
trap cleanup EXIT

fails=0
./stack.sh up distributed > "$work/up.log" 2>&1 || { echo "FAIL  stack did not come up"; tail -n 8 "$work/up.log"; exit 1; }
echo "PASS  encrypted distributed stack is up (OpenBao initialized, nodes healthy)"

"$here/audit.sh" -p "$proj" > "$work/audit.log" 2>&1 || fails=$((fails + 1))
grep -v '^PASS' "$work/audit.log" || true
echo "audit: $(grep -c '^PASS' "$work/audit.log") checks passed, $(grep -c '^FAIL' "$work/audit.log") failed, $(grep -c '^WARN' "$work/audit.log") warnings"

mkdir -p "$work/hard-client"
{
    printf 'S3_ACCESS_KEY=%s\n' "$(cat secrets/root/root-access-key)"
    printf 'S3_SECRET_KEY=%s\n' "$(cat secrets/root/root-secret-key)"
    printf 'STATS_PASSWORD=unused\n'
} > "$work/hard-client/client.env"
chmod 600 "$work/hard-client/client.env"
# shellcheck disable=SC1091
port=$(. ./.env && echo $((ENC_PORT_BASE + 12)))
SMOKE_SCHEME=https SMOKE_CA="$work/certs/ca/ca.crt" "$here/smoke.sh" -e "127.0.0.1:$port" -s "$work/hard-client" || fails=$((fails + 1))

if [ "$fails" -gt 0 ]; then echo "ENCRYPTION TEST: FAIL"; exit 1; fi
echo "ENCRYPTION TEST: PASS"
