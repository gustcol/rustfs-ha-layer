#!/usr/bin/env bash
# Profile azure, shape (a): OpenBao auto-unseals with an Azure Key Vault key (RSA, wrapKey and
# unwrapKey with RSA-OAEP-256), RustFS uses Transit inside OpenBao. Runs against Lowkey Vault.
# What the emulator can and cannot show is listed in docs/EXTERNAL-KMS.md: it accepts any bearer
# token and does not enforce access policies, so wrong-credential and denied-operation checks
# are replaced by key-disabled and identity-endpoint-unreachable checks, or skipped.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=seal-battery.sh
. "${XK_LIB_DIR}/seal-battery.sh"
xk_require_docker || exit 2
xk_init azure-seal
XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${XK_EXT_DIR}/common/docker-compose.openbao.yml" "${XK_EXT_DIR}/common/docker-compose.plugins.yml" "${XK_EXT_DIR}/azure/docker-compose.seal.yml")
trap xk_cleanup EXIT
SEAL_TYPE=azurekeyvault
KEY_NAME=openbao-seal
AZ_HOST="extkms.vault.azure.net:8443"
IMPORT_ARGS="--LOWKEY_VAULT_NAMES=- --LOWKEY_AUTH_RESOURCE=vault.azure.net:8443 --LOWKEY_EXPORT_LOCATION=/state/export.json --LOWKEY_IMPORT_LOCATION=/state/export.json"

# az_api <METHOD> <path> [json]: Key Vault REST call against the emulator (any bearer is accepted).
az_api() {
  local m="$1" p="$2" body="${3:-}"
  docker run --rm --network "${XK_NET}" -v "${XK_STATE}/certs/ca:/ca:ro" --entrypoint curl "${TOOLS_IMAGE}" -sS \
    --cacert /ca/ca.crt -H 'Authorization: Bearer emulator' -H 'Content-Type: application/json' \
    -X "${m}" "https://${AZ_HOST}${p}" ${body:+-d "${body}"}
}
az_versions() { az_api GET "/keys/${KEY_NAME}/versions?api-version=7.4" | python3 -c 'import json,sys; [print(i["kid"].rsplit("/",1)[1]) for i in json.load(sys.stdin).get("value", [])]'; }
az_ready() { az_api GET "/keys/${KEY_NAME}?api-version=7.4" | grep '"kid"' >/dev/null; }
az_set_enabled() { # <true|false>
  local v
  for v in $(az_versions); do az_api PATCH "/keys/${KEY_NAME}/${v}?api-version=7.4" "{\"attributes\":{\"enabled\":$1}}" >/dev/null; done
}

prov_emulator_stop() { xk_net_cut "${XK_PROJECT}-azshim"; }
prov_emulator_start() { xk_net_restore "${XK_PROJECT}-azshim" azshim extkms.vault.azure.net; xk_wait 90 az_ready; }
prov_rotate_key() {
  az_api POST "/keys/${KEY_NAME}/create?api-version=7.4" '{"kty":"RSA","key_size":2048,"key_ops":["encrypt","decrypt","wrapKey","unwrapKey"]}' >/dev/null
  info "key versions after rotation: $(az_versions | wc -l | tr -d ' ')"
}
# The emulator accepts any token, so a wrong credential is modelled as an identity endpoint that
# cannot be reached. The provider-side revocation is modelled as the key being disabled.
prov_wrong_cred() { xk_env_set XK_AZ_IDENTITY_ENDPOINT "http://lowkey:9/token"; xk_dc up -d openbao >/dev/null 2>&1; }
prov_revoke_cred() { az_set_enabled false; }
prov_restore_cred() { az_set_enabled true; xk_env_set XK_AZ_IDENTITY_ENDPOINT "http://lowkey:8080/metadata/identity/oauth2/token"; xk_dc up -d openbao >/dev/null 2>&1; }
prov_denied_op() { return 77; }
prov_notes() {
  note "A small shim (azure/keyvault-shim.py) adds the key version to versionless wrapKey and unwrapKey calls: the real service accepts them, Lowkey Vault answers 405. Lowkey Vault accepts any bearer token and has no access policies; the identity path used here is the App Service style managed identity endpoint it simulates, not Microsoft Entra ID."
}

echo "== setup: Lowkey Vault as extkms.vault.azure.net:8443, one RSA key"
XK_RSA=1
xk_gen_ca "${XK_STATE}/certs/ca"
xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/azure" az-emulator "DNS:extkms.vault.azure.net,DNS:localhost"
XK_RSA=0
P12PASS="$(xk_rand_hex 12)"
xk_env_set XK_AZ_P12_PASS "${P12PASS}"
openssl pkcs12 -export -inkey "${XK_STATE}/certs/azure/tls.key" -in "${XK_STATE}/certs/azure/tls.crt" -name lowkey \
  -passout "pass:${P12PASS}" -out "${XK_STATE}/certs/azure/lowkey.p12"
chmod 644 "${XK_STATE}/certs/azure/lowkey.p12"
chmod 755 "${XK_STATE}/certs/azure"
xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/azshim" az-shim "DNS:extkms.vault.azure.net,DNS:localhost"
chmod 755 "${XK_STATE}/certs/azshim"
chmod 644 "${XK_STATE}/certs/azshim/tls.key"
xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/openbao" openbao "DNS:openbao,DNS:localhost,IP:127.0.0.1"
cp "${XK_STATE}/certs/ca/ca.crt" "${XK_STATE}/certs/openbao/ca.crt"
xk_grant "${OPENBAO_UIDGID}" "${XK_STATE}/certs/openbao"
mkdir -p "${XK_STATE}/azure-state"
chmod 777 "${XK_STATE}/azure-state"
xk_dc up -d lowkey azshim >/dev/null
lowkey_started() { docker logs "${XK_PROJECT}-lowkey" 2>&1 | grep "Started LowkeyVaultApp" >/dev/null; }
xk_wait 60 lowkey_started || { fail "Lowkey Vault did not start"; docker logs "${XK_PROJECT}-lowkey" 2>&1 | grep -i "caused by" | head -3; summary; exit 1; }
az_api POST "/keys/${KEY_NAME}/create?api-version=7.4" '{"kty":"RSA","key_size":2048,"key_ops":["encrypt","decrypt","wrapKey","unwrapKey"]}' >/dev/null
az_ready || { fail "key was not created"; summary; exit 1; }
# From here on the emulator imports its state at start, so a restart keeps key and version.
xk_env_set XK_AZ_LOWKEY_ARGS "${IMPORT_ARGS}"
xk_dc up -d lowkey azshim >/dev/null
xk_wait 90 az_ready || { fail "emulator did not come back with its key"; summary; exit 1; }
info "emulator ready, key ${KEY_NAME} present, state survives a restart of the emulator"

seal_battery
summary
