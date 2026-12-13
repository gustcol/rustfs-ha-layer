#!/usr/bin/env bash
# Real Azure Key Vault test. Creates nothing in Azure. Inputs (environment):
#   REAL_AZ_VAULT_NAME      name of an existing vault (or Managed HSM)
#   REAL_AZ_KEY_NAME        name of ONE existing RSA key (2048 bit or more) in it
#   REAL_AZ_TENANT_ID       tenant of the identity
#   REAL_AZ_CLIENT_ID       application (client) id of the identity
#   REAL_AZ_CERT_FILE       PEM file with the identity's certificate and private key (mode 600)
# Optional: REAL_AZ_RESOURCE (default vault.azure.net; managedhsm.azure.net for Managed HSM),
#           REAL_DRY_RUN=1 validates and prints the plan only.
# The owner creates first: one vault with one RSA key, and one app registration or managed
# identity with the role in azure/role-assignment.json (keys/read, wrap, unwrap on that key).
# Expected cost: a software-protected key in a Standard vault has no monthly key charge and
# operations are USD 0.03 per 10,000 (Azure retail prices API, westeurope, checked 2026-12-12);
# an HSM-protected RSA 2048 key in a Premium vault is USD 1 per month; a Managed HSM pool is
# USD 3.20 per hour.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=seal-battery.sh
. "${XK_LIB_DIR}/seal-battery.sh"
# shellcheck source=real-lib.sh
. "${XK_LIB_DIR}/real-lib.sh"
xk_require_docker || exit 2
real_need REAL_AZ_VAULT_NAME REAL_AZ_KEY_NAME REAL_AZ_TENANT_ID REAL_AZ_CLIENT_ID REAL_AZ_CERT_FILE || exit 2
real_cred_file REAL_AZ_CERT_FILE || exit 2
xk_init real-azure
XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${XK_EXT_DIR}/common/docker-compose.openbao.yml" "${XK_EXT_DIR}/common/docker-compose.plugins.yml" "${XK_EXT_DIR}/azure/docker-compose.seal.real.yml")
trap xk_cleanup EXIT
mkdir -p "${XK_STATE}/secrets/azure"
chmod 700 "${XK_STATE}/secrets/azure"
( umask 077; cp "${REAL_AZ_CERT_FILE}" "${XK_STATE}/secrets/azure/client.pem" )
xk_grant "${OPENBAO_UIDGID}" "${XK_STATE}/secrets/azure"
xk_env_set XK_AZ_VAULT_NAME "${REAL_AZ_VAULT_NAME}"
xk_env_set XK_AZ_KEY_NAME "${REAL_AZ_KEY_NAME}"
xk_env_set XK_AZ_TENANT_ID "${REAL_AZ_TENANT_ID}"
xk_env_set XK_AZ_CLIENT_ID "${REAL_AZ_CLIENT_ID}"
xk_env_set XK_AZ_RESOURCE "${REAL_AZ_RESOURCE:-vault.azure.net}"
if [ "${REAL_DRY_RUN:-0}" = 1 ]; then
  echo "dry run: compose files validate, nothing started, no cloud call"
  xk_dc config -q && echo "compose config: ok"
  exit 0
fi
real_wrong_key() {
  docker rm -f "${XK_PROJECT}-rustfs" "${XK_PROJECT}-openbao" >/dev/null 2>&1
  xk_env_set XK_AZ_KEY_NAME "${REAL_AZ_KEY_NAME}-does-not-exist"
  xk_dc up -d openbao >/dev/null 2>&1
  sleep 20
  if xk_bao_unsealed; then fail "OpenBao unsealed with a key name that does not exist"; else pass "no unseal with a key name that does not exist"; fi
  xk_env_set XK_AZ_KEY_NAME "${REAL_AZ_KEY_NAME}"
}
real_battery azurekeyvault
summary
