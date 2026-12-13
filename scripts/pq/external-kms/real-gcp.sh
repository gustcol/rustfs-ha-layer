#!/usr/bin/env bash
# Real Google Cloud KMS test. Creates nothing in Google Cloud. Inputs (environment):
#   REAL_GCP_PROJECT, REAL_GCP_LOCATION, REAL_GCP_KEY_RING, REAL_GCP_CRYPTO_KEY
#                              an existing symmetric ENCRYPT_DECRYPT key
#   REAL_GCP_CREDENTIALS_FILE  service account key file (mode 600) whose account holds the
#                              custom role in gcp/custom-role-seal.yaml on that key
# Optional: REAL_DRY_RUN=1 validates and prints the plan only.
# The owner creates first: one key ring, one symmetric key (SOFTWARE protection), one service
# account and the role binding. Expected cost: a software key version is USD 0.000082192 per
# hour (about USD 0.06 per month), operations USD 0.03 per 10,000 (Cloud KMS pricing page,
# checked 2026-12-12). An HSM-protected key version is about USD 1 per month.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=seal-battery.sh
. "${XK_LIB_DIR}/seal-battery.sh"
# shellcheck source=real-lib.sh
. "${XK_LIB_DIR}/real-lib.sh"
xk_require_docker || exit 2
real_need REAL_GCP_PROJECT REAL_GCP_LOCATION REAL_GCP_KEY_RING REAL_GCP_CRYPTO_KEY REAL_GCP_CREDENTIALS_FILE || exit 2
real_cred_file REAL_GCP_CREDENTIALS_FILE || exit 2
xk_init real-gcp
XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${XK_EXT_DIR}/common/docker-compose.openbao.yml" "${XK_EXT_DIR}/common/docker-compose.plugins.yml" "${XK_EXT_DIR}/gcp/docker-compose.seal.real.yml")
trap xk_cleanup EXIT
mkdir -p "${XK_STATE}/secrets/gcp"
chmod 700 "${XK_STATE}/secrets/gcp"
( umask 077; cp "${REAL_GCP_CREDENTIALS_FILE}" "${XK_STATE}/secrets/gcp/sa.json" )
xk_grant "${OPENBAO_UIDGID}" "${XK_STATE}/secrets/gcp"
xk_env_set XK_GCP_PROJECT "${REAL_GCP_PROJECT}"
xk_env_set XK_GCP_REGION "${REAL_GCP_LOCATION}"
xk_env_set XK_GCP_KEY_RING "${REAL_GCP_KEY_RING}"
xk_env_set XK_GCP_CRYPTO_KEY "${REAL_GCP_CRYPTO_KEY}"
if [ "${REAL_DRY_RUN:-0}" = 1 ]; then
  echo "dry run: compose files validate, nothing started, no cloud call"
  xk_dc config -q && echo "compose config: ok"
  exit 0
fi
real_wrong_key() {
  docker rm -f "${XK_PROJECT}-rustfs" "${XK_PROJECT}-openbao" >/dev/null 2>&1
  xk_env_set XK_GCP_CRYPTO_KEY "${REAL_GCP_CRYPTO_KEY}-does-not-exist"
  xk_dc up -d openbao >/dev/null 2>&1
  sleep 20
  if xk_bao_unsealed; then fail "OpenBao unsealed with a key name that does not exist"; else pass "no unseal with a key name that does not exist"; fi
  xk_env_set XK_GCP_CRYPTO_KEY "${REAL_GCP_CRYPTO_KEY}"
}
real_battery gcpckms
summary
