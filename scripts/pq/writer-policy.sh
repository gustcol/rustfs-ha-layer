#!/usr/bin/env bash
# The OpenBao policy of the RustFS writer identity grants the minimum that works, and the
# documentation lists exactly that. Checks:
#   1. the policy read back from OpenBao: Transit encrypt and decrypt "update", key "read", KV
#      metadata record "create" and "read" (data path) and "read" (metadata path), "list" on the
#      key list, and nothing else (no update or delete on the KV record, no key creation)
#   2. what RustFS does with the record: the record is deleted, the nodes are restarted (their
#      metadata cache is in memory), and an encrypted PUT and GET must still work. RustFS creates
#      the record on first use with a create-only write; that is why "create" is needed
#   3. the writer token cannot update or delete the record, and cannot create a Transit key
# Needs the single OpenBao profile (ENC_KMS_HA unset) or the HA profile (container openbao1).
# Usage: ENC_TOPOLOGY=readonly|distributed writer-policy.sh
# shellcheck disable=SC2001  # sed is clearer than parameter expansion for indenting output
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
SUF=dist; [ "${ENC_TOPOLOGY}" = readonly ] && SUF=ro
BAO="${P}-openbao"
docker exec "${P}-openbao1" true >/dev/null 2>&1 && BAO="${P}-openbao1"
export BAO_EXEC_CONTAINER="${BAO}"
ROOT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["root_token"])' "${ENC_DIR}/secrets/openbao-init-${SUF}.json")"
W="${ENC_WRITE_HOST}"
KEY=rustfs-sse
REC="rustfs/kms/transit-metadata/${KEY}"

pol="$(bao_exec "${ROOT}" policy read rustfs-writer)"
caps="$(python3 - "${pol}" <<'PY'
import re, sys
out = {}
for m in re.finditer(r'path\s+"([^"]+)"\s*\{\s*capabilities\s*=\s*\[([^\]]*)\]', sys.argv[1]):
    out[m.group(1)] = sorted(c.strip().strip('"') for c in m.group(2).split(","))
for k in sorted(out):
    print(k, ",".join(out[k]))
PY
)"
echo "${caps}" | sed 's/^/      /'
want="secret/data/${REC} create,read
secret/metadata/${REC} read
transit/decrypt/${KEY} update
transit/encrypt/${KEY} update
transit/keys list
transit/keys/${KEY} read"
check_eq "writer policy grants exactly the documented capabilities" "${want}" "${caps}"

bao_exec "${ROOT}" kv metadata delete -mount=secret "${REC}" >/dev/null 2>&1
for n in $(seq 0 3); do docker restart "${P}-node${n}" >/dev/null 2>&1 || docker restart "${P}-writer" >/dev/null 2>&1; [ "${ENC_TOPOLOGY}" = readonly ] && break; done
for _ in $(seq 1 90); do
  ok=1
  for c in $(docker ps --format '{{.Names}}' --filter "name=^${P}-(node|writer)"); do [ "$(docker inspect -f '{{.State.Health.Status}}' "${c}")" = healthy ] || ok=0; done
  [ "${ok}" = 1 ] && break
  sleep 2
done
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
PQ_WORKDIR="${WORK}"
head -c 50000 /dev/urandom >"${WORK}/o"
B="wp-$(date +%s)"
s3 "${W}" s3api create-bucket --bucket "${B}" >/dev/null 2>&1
s3 "${W}" s3api put-bucket-encryption --bucket "${B}" --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
if s3 "${W}" s3api put-object --bucket "${B}" --key o --body /work/o >/dev/null 2>&1; then pass "encrypted PUT works with the metadata record deleted (RustFS recreated it)"; else fail "encrypted PUT failed without the metadata record"; fi
s3r haproxy:8443 s3api get-object --bucket "${B}" --key o /work/g >/dev/null 2>&1
check_eq "object reads back" "$(sha256_of "${WORK}/o")" "$(sha256_of "${WORK}/g" 2>/dev/null)"
if bao_exec "${ROOT}" kv metadata get -mount=secret "${REC}" >/dev/null 2>&1; then pass "the metadata record exists again (created by RustFS on first use)"; else fail "metadata record was not recreated"; fi

# The writer identity itself.
rid="$(grep "^ENC_KMS_WRITER_ROLE_ID_$(echo "${SUF}" | tr '[:lower:]' '[:upper:]')=" "${ENC_DIR}/.env" | cut -d= -f2)"
sid="$(cat "${ENC_DIR}/secrets/${SUF}/kms-writer/secret-id")"
WT="$(docker exec -i "${BAO}" bao write -field=token auth/approle/login role_id="${rid}" secret_id=- <<<"${sid}")"
if bao_exec "${WT}" kv put -mount=secret "${REC}" x=y >/dev/null 2>&1; then fail "writer token could update the metadata record"; else pass "writer token cannot update the metadata record"; fi
if bao_exec "${WT}" kv metadata delete -mount=secret "${REC}" >/dev/null 2>&1; then fail "writer token could delete the metadata record"; else pass "writer token cannot delete the metadata record"; fi
if bao_exec "${WT}" write -f transit/keys/other-key >/dev/null 2>&1; then fail "writer token could create a Transit key"; else pass "writer token cannot create a Transit key"; fi
summary
