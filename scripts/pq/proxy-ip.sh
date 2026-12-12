#!/usr/bin/env bash
# The client address reaches RustFS through HAProxy: source-IP policies see the client, not the
# proxy. Black-box test with an IAM policy that denies GetObject to one client address:
#   1. client A (denied address) behind the proxy is refused: RustFS saw A, not the proxy.
#   2. client B (another address) is allowed: the policy is not a blanket deny.
#   3. client B sends X-Forwarded-For: <address of A> through the proxy: still allowed, the edge
#      proxy removes client-supplied forwarding headers.
#   4. client B talks to a node directly with X-Forwarded-For: <address of A>: still allowed,
#      because B is not a trusted proxy (RUSTFS_TRUSTED_PROXY_NETWORKS lists only HAProxy).
#   5. Config check: the proxy sets X-Forwarded-Proto itself (a client-supplied value is overwritten).
# Usage: ENC_TOPOLOGY=readonly|distributed proxy-ip.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
W="${ENC_WRITE_HOST}"
NODE="${W}"
[ "${ENC_TOPOLOGY}" = readonly ] || NODE=node1
WORK="$(mktemp -d)"
trap 'docker rm -f "${P}-ipA" "${P}-ipB" >/dev/null 2>&1; rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
echo hello >"${WORK}/o"
B="ip-$(date +%s)"
s3 "${W}" s3api create-bucket --bucket "${B}" >/dev/null 2>&1
s3 "${W}" s3api put-object --bucket "${B}" --key o --body /work/o >/dev/null || { fail "setup PUT failed"; summary; exit 1; }

mkclient() { docker run -d --name "${P}-$1" --network "${ENC_NET}" "${TOOLS_IMAGE}" sleep 600 >/dev/null; docker inspect -f "{{(index .NetworkSettings.Networks \"${ENC_NET}\").IPAddress}}" "${P}-$1"; }
IPA="$(mkclient ipA)"
IPB="$(mkclient ipB)"
info "client A ${IPA}, client B ${IPB}"

UK="ipu$(openssl rand -hex 4)"
USK="$(openssl rand -hex 16)"
POL="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"s3:*\"],\"Resource\":[\"arn:aws:s3:::*\"]},{\"Effect\":\"Deny\",\"Action\":[\"s3:GetObject\"],\"Resource\":[\"arn:aws:s3:::*\"],\"Condition\":{\"IpAddress\":{\"aws:SourceIp\":[\"${IPA}/32\"]}}}]}"
printf '%s' "${POL}" | adminapi "${W}" PUT "/rustfs/admin/v3/add-canned-policy?name=pq-srcip" --data-binary @- >/dev/null
printf '{"secretKey":"%s","status":"enabled"}' "${USK}" | adminapi "${W}" PUT "/rustfs/admin/v3/add-user?accessKey=${UK}" --data-binary @- >/dev/null
adminapi "${W}" PUT "/rustfs/admin/v3/set-user-or-group-policy?policyName=pq-srcip&userOrGroup=${UK}&isGroup=false" >/dev/null

# Presigned URLs, so that an extra header sent by the test does not become part of the signature
# (curl --aws-sigv4 would sign it, and a proxy that removes it would turn the test into a
# signature failure).
( umask 077; printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\nAWS_DEFAULT_REGION=us-east-1\n' "${UK}" "${USK}" >"${WORK}/u.env" )
presign() { # presign <host:port> -> URL
  printf '[default]\ns3 =\n  addressing_style = path\n' >"${WORK}/aws.cfg"
  docker run --rm --network "${ENC_NET}" --env-file "${WORK}/u.env" -e AWS_CONFIG_FILE=/c -v "${WORK}/aws.cfg:/c:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" -e AWS_CA_BUNDLE=/ca/ca.crt \
    "${AWSCLI_IMAGE}" --endpoint-url "${ENC_SCHEME}://$1" s3 presign "s3://${B}/o" --expires-in 600
}
# get <client> <host:port> [extra curl args]: HTTP status of the presigned GET, sent from that client.
get() {
  local c="$1" target="$2" url
  shift 2
  url="$(presign "${target}")"
  docker exec "${P}-${c}" curl -s -m 15 -o /dev/null -w '%{http_code}' --cacert /ca.crt "$@" "${url}"
}
for c in ipA ipB; do docker cp "${ENC_DIR}/certs/ca/ca.crt" "${P}-${c}:/ca.crt" >/dev/null; done
sleep 3
PORT=8443; [ "${ENC_SCHEME}" = https ] || PORT=8080
check_eq "A through the proxy is denied (RustFS sees the client address)" 403 "$(get ipA "haproxy:${PORT}")"
check_eq "B through the proxy is allowed" 200 "$(get ipB "haproxy:${PORT}")"
check_eq "B through the proxy with a spoofed X-Forwarded-For (A's address) is still allowed" 200 "$(get ipB "haproxy:${PORT}" -H "X-Forwarded-For: ${IPA}")"
check_eq "B directly at a node with a spoofed X-Forwarded-For is still allowed (B is not a trusted proxy)" 200 "$(get ipB "${NODE}:9000" -H "X-Forwarded-For: ${IPA}")"
check_eq "A directly at a node is denied (its own address)" 403 "$(get ipA "${NODE}:9000")"
n="$(docker exec "${P}-haproxy" grep -c 'http-request set-header X-Forwarded-Proto' /usr/local/etc/haproxy/haproxy.cfg)"
if [ "${n}" -ge 1 ]; then pass "HAProxy sets X-Forwarded-Proto itself (config)"; else fail "no X-Forwarded-Proto set-header in the HAProxy config"; fi
adminapi "${W}" DELETE "/rustfs/admin/v3/remove-user?accessKey=${UK}" >/dev/null 2>&1
summary
