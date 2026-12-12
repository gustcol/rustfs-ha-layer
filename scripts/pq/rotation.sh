#!/usr/bin/env bash
# Transit key rotation with existing encrypted objects. The operator rotates the key in OpenBao
# (RustFS identities cannot). Checks:
#   - an object written before the rotation is still readable after it,
#   - an object written after the rotation is readable,
# (The Transit version prefix is not visible with grep in xl.meta: the envelope is stored encoded.
# So the old-version wrap is shown by the old object still opening after the key moved on.)
# Rewrapping stored envelopes onto the new version (RustFS admin rekey sweep) is not exercised
# here. Uses the root token from the test bootstrap file; test setup only.
# Usage: ENC_TOPOLOGY=readonly|distributed rotation.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
SUF=ro
[ "${ENC_TOPOLOGY}" = readonly ] || SUF=dist
TOKEN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["root_token"])' "${ENC_DIR}/secrets/openbao-init-${SUF}.json")"
W="${ENC_WRITE_HOST}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
B="rot-$(date +%s)"
head -c 100000 /dev/urandom >"${WORK}/a.bin"
head -c 100000 /dev/urandom >"${WORK}/b.bin"
s3 "${W}" s3api create-bucket --bucket "${B}" >/dev/null
s3 "${W}" s3api put-bucket-encryption --bucket "${B}" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
s3 "${W}" s3api put-object --bucket "${B}" --key before --body /work/a.bin >/dev/null || fail "PUT before rotation failed"
v0="$(bao_exec "${TOKEN}" read -field=latest_version transit/keys/rustfs-sse)"
bao_exec "${TOKEN}" write -f transit/keys/rustfs-sse/rotate >/dev/null
v1="$(bao_exec "${TOKEN}" read -field=latest_version transit/keys/rustfs-sse)"
info "Transit key latest_version: ${v0} -> ${v1}"
if [ "${v1}" -gt "${v0}" ]; then pass "key rotated in OpenBao (version ${v0} to ${v1})"; else fail "rotation did not advance the key version"; fi
s3 "${W}" s3api put-object --bucket "${B}" --key after --body /work/b.bin >/dev/null || fail "PUT after rotation failed"
for k in before after; do
  f="a"; [ "${k}" = after ] && f="b"
  s3r haproxy:8443 s3api get-object --bucket "${B}" --key "${k}" /work/out >/dev/null 2>&1
  check_eq "object '${k}' reads back identical after the rotation" "$(sha256_of "${WORK}/${f}.bin")" "$(sha256_of "${WORK}/out" 2>/dev/null)"
  rm -f "${WORK}/out"
done
summary
