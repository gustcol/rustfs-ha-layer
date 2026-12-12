#!/usr/bin/env bash
# One node of the encrypted distributed cluster is killed while clients read an SSE-S3 object
# through HAProxy over TLS (TLS also on the HAProxy to backend hop). Measures the gap in
# successful reads. The base HA layer found that a short HAProxy check timeout made every
# surviving node fail its check and took the whole cluster out for tens of seconds; the
# configs here use the same settings that fixed that (timeout check 3s, init-state fully-down).
# PASS: longest run of failed reads after the kill is at most 5 s, and reads succeed again at the
# end, also after the node is started again (a restarted node must not get traffic early).
# Usage: ENC_TOPOLOGY=distributed node-kill.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ENC_TOPOLOGY="${ENC_TOPOLOGY:-distributed}"
load_env || exit 2
P="${ENC_PROJECT}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
B="kill-$(date +%s)"
head -c 262144 /dev/urandom >"${WORK}/o.bin"
s3 "${ENC_WRITE_HOST}" s3api create-bucket --bucket "${B}" >/dev/null
s3 "${ENC_WRITE_HOST}" s3api put-bucket-encryption --bucket "${B}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
s3 "${ENC_WRITE_HOST}" s3api put-object --bucket "${B}" --key o --body /work/o.bin >/dev/null || { fail "setup PUT failed"; summary; exit 1; }

DUR=70
docker rm -f "${P}-killload" >/dev/null 2>&1
docker run -d --name "${P}-killload" --network "${ENC_NET}" -v "${ENC_DIR}/secrets/reader:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" "${TOOLS_IMAGE}" sh -c '
  end=$(( $(date +%s) + '"${DUR}"' ))
  umask 077; printf "user = \"%s:%s\"\n" "$(cat /run/secrets/access-key)" "$(cat /run/secrets/secret-key)" >/tmp/c.cfg
  while [ "$(date +%s)" -lt "$end" ]; do
    code=$(curl -s -m 5 -o /dev/null -w "%{http_code}" --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" \
      -K /tmp/c.cfg "https://haproxy:8443/'"${B}"'/o")
    echo "$(date +%s) $code"
    sleep 0.2
  done' >/dev/null
sleep 12
T_KILL="$(date +%s)"
docker kill "${P}-node3" >/dev/null
info "node3 killed"
sleep 25
T_START="$(date +%s)"
docker start "${P}-node3" >/dev/null
info "node3 started again"
docker wait "${P}-killload" >/dev/null
docker logs "${P}-killload" >"${WORK}/series" 2>/dev/null || true
docker rm -f "${P}-killload" >/dev/null 2>&1
total="$(grep -c . "${WORK}/series")"
bad="$(awk '$2 != 200' "${WORK}/series" | wc -l | tr -d ' ')"
# Longest failure run, in seconds, between the first and the last failed request of a run.
gap="$(awk '{ if ($2 != 200) { if (!inrun) { start = $1; inrun = 1 } last = $1; if (last - start + 1 > max) max = last - start + 1 } else inrun = 0 } END { print max + 0 }' "${WORK}/series")"
info "requests: ${total}, failed: ${bad}, longest failure run: ${gap}s (kill at +$((T_KILL - $(head -1 "${WORK}/series" | cut -d' ' -f1)))s, restart at +$((T_START - $(head -1 "${WORK}/series" | cut -d' ' -f1)))s)"
if [ "${gap}" -le 5 ]; then pass "longest failure run after the node kill is ${gap}s (limit 5s)"; else fail "failure run of ${gap}s after the node kill"; fi
last="$(tail -1 "${WORK}/series" | cut -d' ' -f2)"
check_eq "reads succeed at the end of the run" 200 "${last}"
for _ in $(seq 1 60); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' "${P}-node3")" = healthy ] && break
  sleep 2
done
check_eq "node3 healthy again" healthy "$(docker inspect -f '{{.State.Health.Status}}' "${P}-node3")"
summary
