#!/usr/bin/env bash
# Profile aws, shape (a): OpenBao auto-unseals with an AWS KMS key, RustFS uses Transit inside
# OpenBao. Runs against the moto emulator; no AWS account, nothing leaves the host.
# Usage: aws.sh        (set EXTKMS_RUNDIR, RUSTFS_IMAGE, OPENBAO_IMAGE for the host)
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=aws-lib.sh
. "${XK_LIB_DIR}/aws-lib.sh"
# shellcheck source=seal-battery.sh
. "${XK_LIB_DIR}/seal-battery.sh"
xk_require_docker || exit 2
xk_init aws-seal
XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${XK_EXT_DIR}/common/docker-compose.openbao.yml" "${XK_EXT_DIR}/common/docker-compose.plugins.yml" "${XK_EXT_DIR}/aws/docker-compose.seal.yml")
trap xk_cleanup EXIT
SEAL_TYPE=awskms
CRED_DIR="${XK_STATE}/secrets/aws"
SEAL_USER=openbao-seal

prov_emulator_stop() { xk_net_cut "${XK_PROJECT}-moto"; }
prov_emulator_start() { xk_net_restore "${XK_PROJECT}-moto" moto; xk_wait 30 moto_ready; }
prov_rotate_key() {
  moto_admin kms enable-key-rotation --key-id "${KEY_ID}" >/dev/null
  moto_admin kms rotate-key-on-demand --key-id "${KEY_ID}" >/dev/null && info "rotate-key-on-demand accepted by the emulator"
}
prov_wrong_cred() {
  cp "${CRED_DIR}/credentials" "${CRED_DIR}/credentials.good"
  ( umask 077; printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "$(cat "${CRED_DIR}/credentials.id")" "$(xk_rand_hex 20)" >"${CRED_DIR}/credentials" )
  xk_grant "${OPENBAO_UIDGID}" "${CRED_DIR}"
}
prov_revoke_cred() {
  moto_admin iam delete-access-key --user-name "${SEAL_USER}" --access-key-id "$(cat "${CRED_DIR}/credentials.id")" >/dev/null
}
prov_restore_cred() {
  moto_new_key "${SEAL_USER}" "${CRED_DIR}/credentials.new" && mv "${CRED_DIR}/credentials.new" "${CRED_DIR}/credentials" && mv "${CRED_DIR}/credentials.new.id" "${CRED_DIR}/credentials.id"
  xk_grant "${OPENBAO_UIDGID}" "${CRED_DIR}"
}
prov_denied_op() {
  local out
  out="$(moto_aws "${CRED_DIR}" kms schedule-key-deletion --key-id "${KEY_ID}" 2>&1)"
  grep -q AccessDenied <<<"${out}" || return 1
  out="$(moto_aws "${CRED_DIR}" kms generate-data-key --key-id "${KEY_ID}" --key-spec AES_256 2>&1)"
  grep -q AccessDenied <<<"${out}"
}
prov_notes() {
  note "moto does not match a key ARN in a KMS Resource element, so the emulator run used Resource \"*\" for the same three actions. The shipped policy names the key ARN."
}

echo "== setup: moto, one key, one IAM identity with the seal policy"
mkdir -p "${CRED_DIR}"
chmod 700 "${CRED_DIR}"
xk_dc up -d moto >/dev/null
xk_wait 60 moto_ready || { echo "moto did not start"; exit 1; }
moto_auth inf
KEY_ID="$(moto_aws - kms create-key --query KeyMetadata.KeyId --output text)"
[ -n "${KEY_ID}" ] || { fail "could not create the emulator key"; summary; exit 1; }
moto_make_user "${SEAL_USER}" "${XK_EXT_DIR}/aws/iam-policy-seal.json" "${CRED_DIR}/credentials" || { fail "IAM setup failed"; summary; exit 1; }
moto_auth 0
xk_grant "${OPENBAO_UIDGID}" "${CRED_DIR}"
xk_env_set XK_AWS_KEY_ID "${KEY_ID}"
xk_env_set XK_AWS_REGION "${AWS_REGION_T}"
xk_env_set XK_AWS_ENDPOINT "http://moto:5000"
info "key created, IAM enforcement on"
# Before OpenBao exists, show that enforcement is real: no credentials, no service.
check_fails "unauthenticated request to the emulator is refused" docker run --rm --network "${XK_NET}" \
  -e AWS_ACCESS_KEY_ID=bogus -e AWS_SECRET_ACCESS_KEY=bogus -e AWS_DEFAULT_REGION="${AWS_REGION_T}" "${AWSCLI_IMAGE}" \
  --endpoint-url http://moto:5000 kms list-keys

xk_gen_ca "${XK_STATE}/certs/ca"
xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/openbao" openbao "DNS:openbao,DNS:localhost,IP:127.0.0.1"
xk_grant "${OPENBAO_UIDGID}" "${XK_STATE}/certs/openbao"

seal_battery
summary
