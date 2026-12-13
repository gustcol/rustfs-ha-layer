#!/usr/bin/env bash
# Real AWS account test. Creates nothing in AWS. Inputs (environment):
#   REAL_AWS_KEY_ID            id, ARN or alias of ONE existing symmetric KMS key
#   REAL_AWS_REGION            region of that key
#   REAL_AWS_CREDENTIALS_FILE  shared credentials file (mode 600) of an identity that is allowed
#                              kms:Encrypt, kms:Decrypt, kms:DescribeKey on the key, plus
#                              kms:GenerateDataKey and kms:ListKeys when REAL_AWS_NATIVE=1
# Optional: REAL_AWS_NATIVE=1 also tests shape (c), RustFS calling KMS directly.
#           REAL_DRY_RUN=1 validates and prints the plan only.
# The owner creates first: one symmetric ENCRYPT_DECRYPT KMS key and one IAM identity with the
# policy in deploy/encryption/external-kms/aws/iam-policy-seal.json. Expected cost:
# the key is USD 1 per month (prorated hourly); the test makes a few requests, far below the
# free tier of 20,000 requests per month (AWS KMS pricing page, checked 2026-12-12).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=seal-battery.sh
. "${XK_LIB_DIR}/seal-battery.sh"
# shellcheck source=real-lib.sh
. "${XK_LIB_DIR}/real-lib.sh"
xk_require_docker || exit 2
real_need REAL_AWS_KEY_ID REAL_AWS_REGION REAL_AWS_CREDENTIALS_FILE || exit 2
real_cred_file REAL_AWS_CREDENTIALS_FILE || exit 2
xk_init real-aws
XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${XK_EXT_DIR}/common/docker-compose.openbao.yml" "${XK_EXT_DIR}/common/docker-compose.plugins.yml" "${XK_EXT_DIR}/aws/docker-compose.seal.real.yml")
trap xk_cleanup EXIT
SEAL_TYPE=awskms
mkdir -p "${XK_STATE}/secrets/aws"
chmod 700 "${XK_STATE}/secrets/aws"
( umask 077; cp "${REAL_AWS_CREDENTIALS_FILE}" "${XK_STATE}/secrets/aws/credentials" )
xk_grant "${OPENBAO_UIDGID}" "${XK_STATE}/secrets/aws"
xk_env_set XK_AWS_KEY_ID "${REAL_AWS_KEY_ID}"
xk_env_set XK_AWS_REGION "${REAL_AWS_REGION}"
if [ "${REAL_DRY_RUN:-0}" = 1 ]; then
  echo "dry run: compose files validate, nothing started, no cloud call"
  xk_dc config -q && echo "compose config: ok"
  exit 0
fi
real_wrong_key() {
  docker rm -f "${XK_PROJECT}-rustfs" "${XK_PROJECT}-openbao" >/dev/null 2>&1
  xk_env_set XK_AWS_KEY_ID "${REAL_AWS_KEY_ID}-does-not-exist"
  xk_dc up -d openbao >/dev/null 2>&1
  sleep 20
  if xk_bao_unsealed; then fail "OpenBao unsealed with a key id that does not exist"; else pass "no unseal with a key id that does not exist"; fi
  xk_env_set XK_AWS_KEY_ID "${REAL_AWS_KEY_ID}"
}
real_battery awskms
if [ "${REAL_AWS_NATIVE:-0}" = 1 ]; then
  echo "== 5. Shape (c): RustFS calls AWS KMS directly (needs kms:GenerateDataKey and kms:ListKeys)"
  XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${XK_EXT_DIR}/aws/docker-compose.native.real.yml")
  docker rm -f "${XK_PROJECT}-openbao" "${XK_PROJECT}-rustfs" >/dev/null 2>&1
  xk_dc up -d rustfs >/dev/null
  xk_wait 120 xk_rustfs_ready || { fail "RustFS not ready with the aws backend"; xk_rustfs_logs | tail -5 | cut -c1-200; }
  xk_bucket native-bucket enc
  xk_roundtrip "SSE-S3 round trip with RUSTFS_KMS_BACKEND=aws on the real key" native-bucket nat1
fi
summary
