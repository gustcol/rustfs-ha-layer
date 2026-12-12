#!/usr/bin/env bash
# (e) What happens to encrypted reads and writes while OpenBao is down, and how fast the
# system recovers when it is back. Measured, not assumed:
#   1. Write two SSE-S3 objects ("warm", "cold") and read "warm" once from the writer and from a
#      second node, so any data-key cache on those nodes is populated. "cold" is never read.
#   2. Stop OpenBao.
#   3. Poll "warm" on two nodes every INTERVAL seconds, for at most WINDOW seconds, and print the
#      last success and the first failure. This is the cache window, if there is one.
#   4. Read "cold" (never decrypted since the start of this test): must fail, must not return
#      data. Write a new encrypted object: must fail.
#   5. Start OpenBao, unseal it (Shamir seal in this test setup), and time how long until
#      reads and writes work again.
# PASS means: reads of an object that is not cached fail closed during the outage, writes
# fail during the outage, and both work again after recovery. The warm-object window is
# reported as a measurement, not judged.
# Usage: ENC_TOPOLOGY=readonly|distributed [KMS_WINDOW_SECS=360] [KMS_POLL_SECS=3] kms-outage.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
WINDOW="${KMS_WINDOW_SECS:-360}"
INTERVAL="${KMS_POLL_SECS:-3}"
W="${ENC_WRITE_HOST}"
R=replica0
[ "${ENC_TOPOLOGY}" = readonly ] || R=node1
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
B="kms-outage-$(date +%s)"
head -c 65536 /dev/urandom >"${WORK}/warm.bin"
head -c 65536 /dev/urandom >"${WORK}/cold.bin"
want_warm="$(sha256_of "${WORK}/warm.bin")"
want_cold="$(sha256_of "${WORK}/cold.bin")"

# http_get <host> <key>: prints "<http code> <sha256 of body, 12 chars>"
http_get() {
  docker run --rm --network "${ENC_NET}" -v "${ENC_DIR}/secrets/reader:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" "${TOOLS_IMAGE}" sh -c '
    umask 077; printf "user = \"%s:%s\"\n" "$(cat /run/secrets/access-key)" "$(cat /run/secrets/secret-key)" >/tmp/c.cfg
    code=$(curl -s -m 20 -o /tmp/o -w "%{http_code}" --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" \
      -K /tmp/c.cfg "$0://$1:9000/$2/$3")
    echo "$code $(sha256sum /tmp/o | cut -c1-12)"' "${ENC_SCHEME}" "$1" "${B}" "$2"
}
http_put() { # http_put <host> <key> <file>: prints the http code
  docker run --rm --network "${ENC_NET}" -v "${ENC_DIR}/secrets/root:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" \
    -v "$3:/body:ro" "${TOOLS_IMAGE}" sh -c '
    umask 077; printf "user = \"%s:%s\"\n" "$(cat /run/secrets/root-access-key)" "$(cat /run/secrets/root-secret-key)" >/tmp/c.cfg
    curl -s -m 40 -o /dev/null -w "%{http_code}" -X PUT --data-binary @/body --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" \
      -K /tmp/c.cfg "$0://$1:9000/$2/$3"' "${ENC_SCHEME}" "$1" "${B}" "$2"
}

s3 "${W}" s3api create-bucket --bucket "${B}" >/dev/null
s3 "${W}" s3api put-bucket-encryption --bucket "${B}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
check_eq "PUT warm object while OpenBao is up" 200 "$(http_put "${W}" warm "${WORK}/warm.bin")"
check_eq "PUT cold object while OpenBao is up" 200 "$(http_put "${W}" cold "${WORK}/cold.bin")"
for h in "${W}" "${R}"; do
  got="$(http_get "${h}" warm)"
  check_eq "warm-up read of warm object from ${h}" "200 ${want_warm:0:12}" "${got}"
done

docker stop "${P}-openbao" >/dev/null
T0="$(date +%s)"
info "OpenBao stopped"

info "polling the warm object every ${INTERVAL}s for up to ${WINDOW}s, until it fails on both nodes"
first_fail_w=""
first_fail_r=""
last_ok_w=""
last_ok_r=""
while [ $(($(date +%s) - T0)) -lt "${WINDOW}" ]; do
  el=$(($(date +%s) - T0))
  gw="$(http_get "${W}" warm)"
  gr="$(http_get "${R}" warm)"
  if [ "${gw}" = "200 ${want_warm:0:12}" ]; then last_ok_w="${el}s"; elif [ -z "${first_fail_w}" ]; then first_fail_w="${el}s (HTTP ${gw%% *})"; fi
  if [ "${gr}" = "200 ${want_warm:0:12}" ]; then last_ok_r="${el}s"; elif [ -z "${first_fail_r}" ]; then first_fail_r="${el}s (HTTP ${gr%% *})"; fi
  if [ -n "${first_fail_w}" ] && [ -n "${first_fail_r}" ]; then break; fi
  sleep "${INTERVAL}"
done
info "MEASURED warm object on ${W}: last success ${last_ok_w:-none}, first failure ${first_fail_w:-none within ${WINDOW}s}"
info "MEASURED warm object on ${R}: last success ${last_ok_r:-none}, first failure ${first_fail_r:-none within ${WINDOW}s}"

code="$(http_get "${W}" cold)"
if [ "${code%% *}" != 200 ] && [ "${code#* }" != "${want_cold:0:12}" ]; then pass "never-read object fails closed on ${W} during the outage (HTTP ${code%% *})"; else fail "never-read object was served on ${W} during the outage (${code})"; fi
code="$(http_get "${R}" cold)"
if [ "${code%% *}" != 200 ] && [ "${code#* }" != "${want_cold:0:12}" ]; then pass "never-read object fails closed on ${R} during the outage (HTTP ${code%% *})"; else fail "never-read object was served on ${R} during the outage (${code})"; fi
pc="$(http_put "${W}" new-during-outage "${WORK}/cold.bin")"
case "${pc}" in 2*) fail "encrypted PUT succeeded during the outage (${pc})" ;; *) pass "encrypted PUT fails during the outage (HTTP ${pc})" ;; esac
rd="$(docker run --rm --network "${ENC_NET}" -v "${ENC_DIR}/certs/ca:/ca:ro" "${TOOLS_IMAGE}" curl -s -m 10 -o /dev/null -w '%{http_code}' --cacert /ca/ca.crt "${ENC_SCHEME}://${W}:9000/health/ready")"
info "MEASURED /health/ready on ${W} during the outage: ${rd}"

docker start "${P}-openbao" >/dev/null
TS="$(date +%s)"
"${ENC_DIR}/openbao-bootstrap.sh" "${ENC_TOPOLOGY}" >/dev/null 2>&1 || fail "bootstrap/unseal after restart failed"
info "OpenBao restarted and unsealed after $(($(date +%s) - TS))s"
rec=""
for _ in $(seq 1 60); do
  got="$(http_get "${W}" cold)"
  if [ "${got}" = "200 ${want_cold:0:12}" ]; then rec="$(($(date +%s) - TS))"; break; fi
  sleep 2
done
if [ -n "${rec}" ]; then pass "cold object readable again ${rec}s after OpenBao was restarted and unsealed"; else fail "cold object not readable within 120s after recovery"; fi
check_eq "encrypted PUT works again" 200 "$(http_put "${W}" after-recovery "${WORK}/cold.bin")"
# The second node can lag the first: poll it and report how long it takes.
recr=""
for _ in $(seq 1 60); do
  if [ "$(http_get "${R}" after-recovery)" = "200 ${want_cold:0:12}" ]; then recr="$(($(date +%s) - TS))"; break; fi
  sleep 2
done
if [ -n "${recr}" ]; then pass "object written after recovery reads back on ${R} ${recr}s after OpenBao was restarted and unsealed"; else fail "${R} did not serve the object within 120s after recovery"; fi
summary
