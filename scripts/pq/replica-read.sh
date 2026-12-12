#!/usr/bin/env bash
# (d) Objects the writer encrypted are readable through every replica, and the replica
# identity in OpenBao can decrypt but not encrypt.
#  1. Writer PUTs an SSE-S3 object (bucket default encryption), an SSE-C object and an 8 MiB
#     random SSE-S3 object. Each replica is asked directly (replica0..3:9000) and the edge
#     (HAProxy) is asked several times. SHA-256 must match the original.
#  2. KMS split: with the AppRole credentials of the reader role, a Transit decrypt of a
#     ciphertext made by the writer role succeeds and a Transit encrypt is denied.
# Read-only topology only. Note the replicas run with a read-write mount of the shared volume,
# because RustFS 1.0.7 refuses to start on a read-only mount (see the README).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ENC_TOPOLOGY="readonly"
load_env || exit 2
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
B="replica-read-$(date +%s)"
head -c 8388608 /dev/urandom >"${WORK}/big.bin"
head -c 2048 /dev/urandom >"${WORK}/small.bin"
head -c 32 /dev/urandom >"${WORK}/ssec.key"

s3 writer s3api create-bucket --bucket "${B}" >/dev/null
s3 writer s3api put-bucket-encryption --bucket "${B}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
s3 writer s3api put-object --bucket "${B}" --key small --body /work/small.bin >/dev/null
s3 writer s3api put-object --bucket "${B}" --key big --body /work/big.bin >/dev/null
s3 writer s3api put-object --bucket "${B}" --key ssec --body /work/small.bin --sse-customer-algorithm AES256 --sse-customer-key fileb:///work/ssec.key >/dev/null
want_small="$(sha256_of "${WORK}/small.bin")"
want_big="$(sha256_of "${WORK}/big.bin")"

for target in replica0:9000 replica1:9000 replica2:9000 replica3:9000 haproxy:8443 haproxy:8443 haproxy:8443 haproxy:8443; do
  s3r "${target}" s3api get-object --bucket "${B}" --key small "/work/o-small" >/dev/null 2>&1
  check_eq "SSE-S3 2 KiB object via ${target}" "${want_small}" "$(sha256_of "${WORK}/o-small" 2>/dev/null)"
  rm -f "${WORK}/o-small"
done
for target in replica0:9000 replica3:9000 haproxy:8443; do
  s3r "${target}" s3api get-object --bucket "${B}" --key big "/work/o-big" >/dev/null 2>&1
  check_eq "SSE-S3 8 MiB object via ${target}" "${want_big}" "$(sha256_of "${WORK}/o-big" 2>/dev/null)"
  rm -f "${WORK}/o-big"
  s3r "${target}" s3api get-object --bucket "${B}" --key ssec --sse-customer-algorithm AES256 --sse-customer-key fileb:///work/ssec.key "/work/o-ssec" >/dev/null 2>&1
  check_eq "SSE-C object via ${target}" "${want_small}" "$(sha256_of "${WORK}/o-ssec" 2>/dev/null)"
  rm -f "${WORK}/o-ssec"
done

# Writes through the proxy are refused.
code="$(s3r haproxy:8443 s3api put-object --bucket "${B}" --key nope --body /work/small.bin 2>&1 | grep -o '405\|Method Not Allowed' | head -1)"
if [ -n "${code}" ]; then pass "PUT through the edge is refused (${code})"; else fail "PUT through the edge was not answered with 405"; fi

# Isolation of the replica: no writer credential on it, clients only hold a read-only user.
wa="$(docker exec "${ENC_PROJECT}-writer" cat /run/secrets/root-access-key)"
ra="$(docker exec "${ENC_PROJECT}-replica0" cat /run/secrets/root-access-key)"
if [ "${wa}" != "${ra}" ]; then pass "replica0 holds a root credential different from the writer's"; else fail "replica0 holds the writer's root credential"; fi
if s3 replica0:9000 s3api list-buckets >/dev/null 2>&1; then fail "the writer's root credential works on replica0"; else pass "the writer's root credential is rejected by replica0"; fi
if s3r writer s3api put-object --bucket "${B}" --key denied --body /work/small.bin >/dev/null 2>&1; then fail "read-only user could PUT"; else pass "read-only user is denied PUT (AccessDenied)"; fi
if s3r replica0:9000 s3api put-object --bucket "${B}" --key denied2 --body /work/small.bin >/dev/null 2>&1; then fail "read-only user could PUT through a replica"; else pass "read-only user is denied PUT through a replica"; fi

# KMS split of duties, tested against OpenBao directly with the real AppRole identities.
login() { # login <role> -> token
  local role="$1" rid sid
  rid="$(grep "^ENC_KMS_$(echo "${role}" | tr '[:lower:]' '[:upper:]')_ROLE_ID_RO=" "${ENC_DIR}/.env" | cut -d= -f2)"
  sid="$(cat "${ENC_DIR}/secrets/ro/kms-${role}/secret-id")"
  docker exec -i "${BAO_EXEC_CONTAINER:-${ENC_PROJECT}-openbao}" bao write -field=token auth/approle/login role_id="${rid}" secret_id=- <<<"${sid}"
}
WT="$(login writer)"
RT="$(login reader)"
[ -n "${WT}" ] && [ -n "${RT}" ] || { fail "AppRole login failed"; summary; exit 1; }
PT="$(printf 'transit split test' | base64)"
CT="$(bao_exec "${WT}" write -field=ciphertext transit/encrypt/rustfs-sse plaintext="${PT}")"
case "${CT}" in vault:v*) pass "writer role can encrypt (ciphertext prefix ${CT%:*})" ;; *) fail "writer role cannot encrypt" ;; esac
back="$(bao_exec "${RT}" write -field=plaintext transit/decrypt/rustfs-sse ciphertext="${CT}")"
check_eq "reader role can decrypt the writer's ciphertext" "${PT}" "${back}"
if bao_exec "${RT}" write -field=ciphertext transit/encrypt/rustfs-sse plaintext="${PT}" >/dev/null 2>&1; then
  fail "reader role was allowed to encrypt"
else
  pass "reader role is denied Transit encrypt"
fi
if bao_exec "${RT}" read transit/keys/rustfs-sse >/dev/null 2>&1; then fail "reader role can read key metadata"; else pass "reader role is denied key metadata"; fi
if bao_exec "${RT}" write -f transit/keys/rustfs-sse/rotate >/dev/null 2>&1; then fail "reader role can rotate the key"; else pass "reader role cannot rotate the key"; fi
if bao_exec "${WT}" write -f transit/keys/rustfs-sse/rotate >/dev/null 2>&1; then fail "writer role can rotate the key"; else pass "writer role cannot rotate the key (operator only)"; fi
summary
