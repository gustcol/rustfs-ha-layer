#!/usr/bin/env bash
# Initialize, unseal and configure the throwaway OpenBao used by the encrypted stacks:
# Transit engine and key, KV v2 for RustFS key metadata, least-privilege policies, AppRole
# identities for writer and reader nodes. Idempotent. Test setup: the single unseal key and the
# root token are written to secrets/openbao-init.json (mode 600). For anything real use
# auto-unseal (see hsm/ and docs/ENCRYPTION.md) and do not keep a root token around.
#
# Secrets go to secrets/<ro|dist>/kms-<role>/secret-id, role ids to .env as ENC_KMS_<ROLE>_ROLE_ID_<RO|DIST>.
# Usage: openbao-bootstrap.sh readonly|distributed
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${HERE}"
# shellcheck disable=SC1091
. ./.env
case "${1:?topology}" in readonly) SUF=ro ;; distributed) SUF=dist ;; *) echo "bad topology" >&2; exit 2 ;; esac
CNAME="${ENC_PROJECT_BASE}-${SUF}-openbao"
KEY="${ENC_KMS_KEY:-rustfs-sse}"
INIT="${HERE}/secrets/openbao-init-${SUF}.json"
umask 027

bao() { docker exec -i -e "BAO_TOKEN=${TOKEN:-}" "${CNAME}" bao "$@"; }
status_json() { docker exec "${CNAME}" bao status -format=json 2>/dev/null || true; }

# Wait for the listener (status exits 2 when sealed, 1 when not reachable).
for _ in $(seq 1 60); do
  out="$(status_json)"
  [ -n "${out}" ] && break
  sleep 1
done
[ -n "${out:-}" ] || { echo "OpenBao did not answer" >&2; exit 1; }
jget() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1], ""))' "$1"; }

if [ "$(echo "${out}" | jget initialized)" != "True" ]; then
  ( umask 077; docker exec "${CNAME}" bao operator init -key-shares=1 -key-threshold=1 -format=json >"${INIT}" )
  echo "OpenBao initialized (secrets/$(basename "${INIT}"))"
  out="$(status_json)"
fi
if [ "$(echo "${out}" | jget sealed)" = "True" ]; then
  # Shamir seal. With seal "pkcs11" OpenBao unseals itself and never gets here.
  unseal_key="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["unseal_keys_b64"][0])' "${INIT}")"
  printf '%s' "${unseal_key}" | docker exec -i "${CNAME}" sh -c 'bao operator unseal "$(cat)"' >/dev/null
  echo "OpenBao unsealed"
fi
TOKEN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["root_token"])' "${INIT}")"

have_mount() { bao secrets list -format=json | python3 -c 'import json,sys; sys.exit(0 if sys.argv[1] in json.load(sys.stdin) else 1)' "$1"; }
have_auth() { bao auth list -format=json | python3 -c 'import json,sys; sys.exit(0 if sys.argv[1] in json.load(sys.stdin) else 1)' "$1"; }

have_mount transit/ || bao secrets enable transit >/dev/null
have_mount secret/ || bao secrets enable -path=secret -version=2 kv >/dev/null
have_auth approle/ || bao auth enable approle >/dev/null
if ! bao read "transit/keys/${KEY}" >/dev/null 2>&1; then
  # AES-256-GCM key, not exportable (the default), deletion not allowed (the default).
  bao write -f "transit/keys/${KEY}" type=aes256-gcm96 >/dev/null
  echo "Transit key ${KEY} created (aes256-gcm96)"
fi

for role in writer reader; do
  sed "s/@KEY@/${KEY}/g" "openbao/policies/rustfs-${role}.hcl" | bao policy write "rustfs-${role}" - >/dev/null
  bao write "auth/approle/role/rustfs-${role}" token_policies="rustfs-${role}" \
    token_ttl=1h token_max_ttl=24h secret_id_ttl=0 >/dev/null
  dest="secrets/${SUF}/kms-${role}"
  mkdir -p "${dest}"
  if [ ! -s "${dest}/secret-id" ]; then
    bao write -f -field=secret_id "auth/approle/role/rustfs-${role}/secret-id" | tr -d '\n' >"${dest}/secret-id"
    chmod 640 "${dest}/secret-id"
  fi
  rid="$(bao read -field=role_id "auth/approle/role/rustfs-${role}/role-id")"
  var="ENC_KMS_$(echo "${role}" | tr "[:lower:]" "[:upper:]")_ROLE_ID_$(echo "${SUF}" | tr "[:lower:]" "[:upper:]")"
  if ! grep -qx "${var}=${rid}" .env; then
    grep -v "^${var}=" .env >.env.new || true
    printf '%s=%s\n' "${var}" "${rid}" >>.env.new
    chmod 600 .env.new && mv .env.new .env
  fi
done
echo "OpenBao ready: transit key ${KEY}, policies rustfs-writer and rustfs-reader, AppRole identities"
