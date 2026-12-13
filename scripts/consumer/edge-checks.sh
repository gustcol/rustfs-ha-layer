#!/usr/bin/env bash
# Checks of the proxy edge from a throwaway container on the application network.
#
#   edge-checks.sh log <network> <endpoint> <bucket> <proxy container> [ca file]
#       a marker in the query string (where a presigned URL carries its signature) must not appear in the proxy log
#   edge-checks.sh xff <network> <endpoint> <bucket> <root key file> <root secret file> [node url] [ca file]
#       a client-chosen X-Forwarded-For, Forwarded or X-Real-IP must not change the source address a policy sees:
#       aws:SourceIp allows only an address nobody has, and every spoofed signed GET must get 403; a control with the
#       client's real address must get 200. With a node url, the same checks run directly against the node; set
#       XFF_NODE_UNREACHABLE=1 when that node must not be reachable from <network> at all.
#   edge-checks.sh tls <network> <host> <port> <ca file>
#       no TLS 1.2 suite that is not AEAD (no CBC) is accepted
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
cmd=${1:?log or tls}
shift
PY_ENV=()
PY_DOCKER_OPTS=()
case $cmd in
log)
    net=${1:?network} endpoint=${2:?endpoint} bucket=${3:?bucket} proxy=${4:?proxy container} ca=${5:-}
    marker=secvmarker$(date +%s)
    [ -z "$ca" ] || PY_DOCKER_OPTS+=(-v "$ca:/s/ca.pem:ro")
    run_py "$net" "$here/py/logmarker.py" "$endpoint" "$bucket" "$marker" ${ca:+/s/ca.pem} > /dev/null
    sleep 1
    n=$(docker logs "$proxy" 2>&1 | grep -c "$marker" || true)
    sent=$(docker logs "$proxy" 2>&1 | grep -c "nt-ci-marker" || true)
    if [ "$n" -eq 0 ] && [ "$sent" -ge 2 ]; then echo "PASS proxy-log-has-no-query ($sent request lines logged, 0 with the marker)"; exit 0; fi
    echo "FAIL proxy-log-has-no-query (marker lines: $n, request lines logged: $sent)"
    exit 1
    ;;
xff)
    net=${1:?network} endpoint=${2:?endpoint} bucket=${3:?bucket} rk=${4:?root access key file} rs=${5:?root secret key file} node=${6:-} ca=${7:-}
    PY_ENV=(-e "ENDPOINT=$endpoint" -e "BUCKET=$bucket" -e ROOT_ACCESS_KEY_FILE=/s/rk -e ROOT_SECRET_KEY_FILE=/s/rs -e "NODE_URL=$node" -e "EXPECT_NODE_UNREACHABLE=${XFF_NODE_UNREACHABLE:-0}")
    PY_DOCKER_OPTS=(-v "$rk:/s/rk:ro" -v "$rs:/s/rs:ro")
    [ -z "$ca" ] || { PY_DOCKER_OPTS+=(-v "$ca:/s/ca.pem:ro"); PY_ENV+=(-e S3_CA_FILE=/s/ca.pem); }
    run_py "$net" "$here/py/xff.py"
    exit $?
    ;;
tls)
    net=${1:?network} host=${2:?host} port=${3:?port} ca=${4:?ca file}
    PY_DOCKER_OPTS+=(-v "$ca:/s/ca.pem:ro")
    if out=$(run_py "$net" "$here/py/tlsscan.py" "$host" "$port" /s/ca.pem 2>&1); then echo "PASS tls-no-cbc"; else echo "FAIL tls-no-cbc"; fi
    echo "$out"
    ;;
*) echo "usage: edge-checks.sh log|xff|tls ..." >&2; exit 2 ;;
esac
