#!/usr/bin/env bash
# Profile aws, shape (c): RustFS 1.0.7 calls AWS KMS directly (RUSTFS_KMS_BACKEND=aws), no
# OpenBao. Runs against the moto emulator. This is the shape where the cloud key wraps every
# per-object data key, so the cloud provider is on the PUT and GET path.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=aws-lib.sh
. "${XK_LIB_DIR}/aws-lib.sh"
xk_require_docker || exit 2
xk_init aws-native
XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${XK_EXT_DIR}/aws/docker-compose.native.yml")
trap xk_cleanup EXIT
CRED_DIR="${XK_STATE}/secrets/aws"
USER_N=rustfs-native
ENC_B=enc-bucket

wait_rustfs() { xk_wait 90 xk_rustfs_ready; }

echo "== setup: moto, one key, one IAM identity with the RustFS policy"
mkdir -p "${CRED_DIR}"
chmod 700 "${CRED_DIR}"
xk_dc up -d moto >/dev/null
xk_wait 60 moto_ready || { echo "moto did not start"; exit 1; }
moto_auth inf
KEY_ID="$(moto_aws - kms create-key --query KeyMetadata.KeyId --output text)"
moto_make_user "${USER_N}" "${XK_EXT_DIR}/aws/iam-policy-rustfs-native.json" "${CRED_DIR}/credentials" || { fail "IAM setup failed"; summary; exit 1; }
moto_auth 0
xk_grant "${RUSTFS_UIDGID}" "${CRED_DIR}"
xk_env_set XK_AWS_KEY_ID "${KEY_ID}"
xk_env_set XK_AWS_REGION "${AWS_REGION_T}"
xk_env_set XK_AWS_ENDPOINT "http://moto:5000"
xk_env_set XK_AWS_INSECURE true

echo "== 1. RustFS starts with the aws backend and a least-privilege identity"
xk_dc up -d rustfs >/dev/null
if wait_rustfs; then pass "RustFS 1.0.7 ready with RUSTFS_KMS_BACKEND=aws (startup ListKeys check passed)"; else
  fail "RustFS not ready"; xk_rustfs_logs | tail -8 | cut -c1-220; summary; exit 1; fi
xk_bucket "${ENC_B}" enc && xk_bucket plain-bucket
xk_roundtrip "SSE-S3 object round-trips, data key from GenerateDataKey" "${ENC_B}" obj1
xk_make_object pre.bin extkms-marker-pre
xk_put "${ENC_B}" pre pre.bin
xk_put plain-bucket ctl pre.bin
check_eq "marker of an encrypted object is not in the data volume" "0" "$(xk_marker_in_volume extkms-marker-obj1)"
check_eq "positive control: unencrypted object marker is found" "1" "$(xk_marker_in_volume extkms-marker-pre)"
denied_schedule() { grep -q AccessDenied <<<"$(moto_aws "${CRED_DIR}" kms schedule-key-deletion --key-id "${KEY_ID}" 2>&1)"; }
check_ok "schedule-key-deletion is denied for the RustFS identity" denied_schedule
check_ok "list-keys with the RustFS identity is allowed (startup check)" moto_aws "${CRED_DIR}" kms list-keys

echo "== 2. Cloud endpoint stopped"
xk_make_object warm.bin extkms-marker-warm
xk_put "${ENC_B}" warm warm.bin
xk_get_ok "${ENC_B}" warm warm.bin
xk_net_cut "${XK_PROJECT}-moto"
sleep 3
if xk_get_ok "${ENC_B}" pre pre.bin; then fail "object not read before was readable with KMS down"; else pass "object not read before is not readable with KMS down (fails closed)"; fi
if xk_get_ok "${ENC_B}" warm warm.bin; then info "object read once just before the outage was still readable (cache or retained key)"; else info "object read once just before the outage was NOT readable"; fi
xk_make_object new.bin extkms-marker-new
if xk_put "${ENC_B}" new new.bin; then fail "encrypted PUT succeeded with KMS down"; else pass "encrypted PUT refused with KMS down"; fi
xk_net_restore "${XK_PROJECT}-moto" moto
xk_wait 30 moto_ready
check_ok "reads work again after the endpoint is back, no RustFS restart" xk_wait 90 xk_get_ok "${ENC_B}" pre pre.bin

echo "== 3. Cloud key rotation"
moto_admin kms enable-key-rotation --key-id "${KEY_ID}" >/dev/null
moto_admin kms rotate-key-on-demand --key-id "${KEY_ID}" >/dev/null && info "rotate-key-on-demand accepted by the emulator"
check_ok "object written before rotation is readable, RustFS needed no action" xk_get_ok "${ENC_B}" pre pre.bin
xk_roundtrip "new object after the rotation round-trips" "${ENC_B}" obj2

echo "== 4. Key disabled at the provider"
moto_admin kms disable-key --key-id "${KEY_ID}" >/dev/null
if xk_get_ok "${ENC_B}" pre pre.bin; then
  note "emulator still decrypts with a disabled key; real AWS refuses (aws.rs header), so this step is not conclusive here"
else pass "GET fails while the key is disabled"; fi
moto_admin kms enable-key --key-id "${KEY_ID}" >/dev/null
check_ok "readable again after the key is re-enabled" xk_wait 30 xk_get_ok "${ENC_B}" pre pre.bin

echo "== 5. Revoked credential"
moto_admin iam delete-access-key --user-name "${USER_N}" --access-key-id "$(cat "${CRED_DIR}/credentials.id")" >/dev/null
if xk_get_ok "${ENC_B}" pre pre.bin; then fail "GET worked with a revoked key"; else pass "GET fails with a revoked access key"; fi
if xk_put "${ENC_B}" new new.bin; then fail "PUT worked with a revoked key"; else pass "PUT fails with a revoked access key"; fi
moto_new_key "${USER_N}" "${CRED_DIR}/credentials.new" && mv "${CRED_DIR}/credentials.new" "${CRED_DIR}/credentials" && mv "${CRED_DIR}/credentials.new.id" "${CRED_DIR}/credentials.id"
xk_grant "${RUSTFS_UIDGID}" "${CRED_DIR}"
if xk_wait 20 xk_get_ok "${ENC_B}" pre pre.bin; then pass "new credential file picked up without a restart"; else
  info "new credential file not picked up by the running server (credentials cached by the SDK); restarting RustFS"
  docker restart "${XK_PROJECT}-rustfs" >/dev/null
  wait_rustfs
  check_ok "readable after a RustFS restart with the new credential file" xk_wait 60 xk_get_ok "${ENC_B}" pre pre.bin
fi

echo "== 6. Wrong credential at startup"
docker stop "${XK_PROJECT}-rustfs" >/dev/null
cp "${CRED_DIR}/credentials" "${CRED_DIR}/credentials.good"
( umask 077; printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "$(cat "${CRED_DIR}/credentials.id")" "$(xk_rand_hex 20)" >"${CRED_DIR}/credentials" )
xk_grant "${RUSTFS_UIDGID}" "${CRED_DIR}"
docker start "${XK_PROJECT}-rustfs" >/dev/null
sleep 25
if xk_rustfs_ready >/dev/null 2>&1 && xk_get_ok "${ENC_B}" pre pre.bin; then fail "RustFS serves encrypted data with a wrong credential"; else pass "RustFS does not serve encrypted data with a wrong credential"; fi
info "container state: $(docker inspect -f '{{.State.Status}}' "${XK_PROJECT}-rustfs")"
info "last error lines: $(xk_rustfs_logs | grep -i 'kms\|credential\|denied\|invalid' | tail -2 | cut -c1-200 | tr '\n' '|')"

summary
