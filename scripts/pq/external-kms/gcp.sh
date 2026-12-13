#!/usr/bin/env bash
# Profile gcp, shape (a): OpenBao auto-unseals with a Google Cloud KMS key, RustFS uses Transit
# inside OpenBao. Runs against a community Cloud KMS emulator (gRPC) behind a TLS front that
# answers to cloudkms.googleapis.com on the compose network only. The emulator does not check
# credentials, so wrong-credential is modelled with an unusable key file and revocation with
# disabled key versions; a denied operation cannot be shown.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=seal-battery.sh
. "${XK_LIB_DIR}/seal-battery.sh"
xk_require_docker || exit 2
xk_init gcp-seal
XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${XK_EXT_DIR}/common/docker-compose.openbao.yml" "${XK_EXT_DIR}/common/docker-compose.plugins.yml" "${XK_EXT_DIR}/gcp/docker-compose.seal.yml")
trap xk_cleanup EXIT
SEAL_TYPE=gcpckms
PROJECT=extkms-proj
RING=extkms-ring
CKEY=openbao-seal
BASE="http://gcpkms:8080/v1/projects/${PROJECT}/locations/global"
SA_DIR="${XK_STATE}/secrets/gcp"

gcp_api() { # <METHOD> <path-after-BASE> [json]
  docker run --rm --network "${XK_NET}" --entrypoint curl "${TOOLS_IMAGE}" -sS -X "$1" -H 'Content-Type: application/json' \
    "${BASE}$2" ${3:+-d "$3"}
}
gcp_ready() { gcp_api GET "/keyRings/${RING}/cryptoKeys/${CKEY}" | grep "ENCRYPT_DECRYPT" >/dev/null; }
gcp_versions() { gcp_api GET "/keyRings/${RING}/cryptoKeys/${CKEY}/cryptoKeyVersions" | python3 -c 'import json,sys; [print(v["name"].rsplit("/",1)[1]) for v in json.load(sys.stdin).get("cryptoKeyVersions", [])]'; }
gcp_set_state() { # <ENABLED|DISABLED>
  local v
  for v in $(gcp_versions); do gcp_api PATCH "/keyRings/${RING}/cryptoKeys/${CKEY}/cryptoKeyVersions/${v}?updateMask=state" "{\"state\":\"$1\"}" >/dev/null; done
}
make_sa_file() { # <outfile> <valid|broken>
  local key
  key="$(openssl genrsa 2048 2>/dev/null | openssl pkcs8 -topk8 -nocrypt)"
  [ "$2" = broken ] && key="not a private key"
  ( umask 077
    SA_KEY="${key}" python3 -c '
import json, os
json.dump({"type": "service_account", "project_id": "extkms-proj", "private_key_id": "k1",
           "private_key": os.environ["SA_KEY"], "client_email": "openbao-seal@extkms-proj.iam.gserviceaccount.com",
           "client_id": "1", "token_uri": "https://oauth2.googleapis.com/token"}, open(__import__("sys").argv[1], "w"))' "$1" )
  chmod 600 "$1"
  xk_grant "${OPENBAO_UIDGID}" "${SA_DIR}"
}

prov_emulator_stop() { xk_net_cut "${XK_PROJECT}-gcpkms"; }
prov_emulator_start() { xk_net_restore "${XK_PROJECT}-gcpkms" kms gcpkms; xk_wait 60 gcp_ready; }
prov_rotate_key() {
  gcp_api POST "/keyRings/${RING}/cryptoKeys/${CKEY}/cryptoKeyVersions" '{}' >/dev/null
  local newest
  newest="$(gcp_versions | sort -n | tail -1)"
  gcp_api PATCH "/keyRings/${RING}/cryptoKeys/${CKEY}:updatePrimaryVersion" "{\"cryptoKeyVersionId\":\"${newest}\"}" >/dev/null
  info "key versions after rotation: $(gcp_versions | wc -l | tr -d ' ') (primary: ${newest})"
}
prov_wrong_cred() { cp "${SA_DIR}/sa.json" "${SA_DIR}/sa.good"; make_sa_file "${SA_DIR}/sa.json" broken; }
prov_revoke_cred() { gcp_set_state DISABLED; }
prov_restore_cred() { [ -f "${SA_DIR}/sa.good" ] && mv "${SA_DIR}/sa.good" "${SA_DIR}/sa.json"; gcp_set_state ENABLED; xk_grant "${OPENBAO_UIDGID}" "${SA_DIR}"; }
# At start the seal asks TestIamPermissions for the key permissions (sign, verify, viewPublicKey,
# useToDecrypt, useToEncrypt) and refuses to run only when none is granted. The stub answers
# from a file, so an empty file models an identity with no access to the key. This shows the
# seal's own check, not Google IAM enforcement, and not that a partial grant is caught.
prov_denied_op() {
  local allowed="${XK_STATE}/gcp-policy/allowed" out
  : >"${allowed}"
  docker restart "${XK_PROJECT}-openbao" >/dev/null 2>&1
  sleep 15
  out="$(xk_bao_logs | grep -i 'permission' | tail -1)"
  info "seal answer with no granted permission: $(cut -c1-160 <<<"${out}")"
  local rc=1
  if ! xk_bao_unsealed && [ -n "${out}" ]; then rc=0; fi
  printf '%s\n' cloudkms.cryptoKeyVersions.useToEncrypt cloudkms.cryptoKeyVersions.useToDecrypt cloudkms.cryptoKeys.get >"${allowed}"
  docker restart "${XK_PROJECT}-openbao" >/dev/null 2>&1
  seal_wait_unsealed 120 >/dev/null
  return ${rc}
}
prov_notes() {
  note "The emulator accepts any caller (IAM mode off). The seal reached it only because cloudkms.googleapis.com resolves to the TLS front inside this compose network and the test CA is trusted through SSL_CERT_FILE."
}

echo "== setup: Cloud KMS emulator, TLS front for cloudkms.googleapis.com, one symmetric key"
xk_gen_ca "${XK_STATE}/certs/ca"
xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/openbao" openbao "DNS:openbao,DNS:localhost,IP:127.0.0.1"
cp "${XK_STATE}/certs/ca/ca.crt" "${XK_STATE}/certs/openbao/ca.crt"
xk_grant "${OPENBAO_UIDGID}" "${XK_STATE}/certs/openbao"
xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/gcp" cloudkms "DNS:cloudkms.googleapis.com"
cat "${XK_STATE}/certs/gcp/tls.crt" "${XK_STATE}/certs/gcp/tls.key" >"${XK_STATE}/certs/gcp/front.pem"
chmod 600 "${XK_STATE}/certs/gcp/front.pem"
xk_grant "99:99" "${XK_STATE}/certs/gcp"
mkdir -p "${XK_STATE}/gcp-state" "${SA_DIR}" "${XK_STATE}/gcp-policy"
printf '%s\n' cloudkms.cryptoKeyVersions.useToEncrypt cloudkms.cryptoKeyVersions.useToDecrypt cloudkms.cryptoKeys.get >"${XK_STATE}/gcp-policy/allowed"
chmod 755 "${XK_STATE}/gcp-policy"; chmod 644 "${XK_STATE}/gcp-policy/allowed"
xk_grant "1000:1000" "${XK_STATE}/gcp-state"
chmod 700 "${SA_DIR}"
make_sa_file "${SA_DIR}/sa.json" valid
xk_dc up -d kms iamstub tlsfront >/dev/null
if ! xk_wait 60 docker run --rm --network "${XK_NET}" --entrypoint curl "${TOOLS_IMAGE}" -sf "${BASE}/keyRings"; then fail "emulator REST did not answer"; summary; exit 1; fi
gcp_api POST "/keyRings?keyRingId=${RING}" '{}' >/dev/null
gcp_api POST "/keyRings/${RING}/cryptoKeys?cryptoKeyId=${CKEY}" '{"purpose":"ENCRYPT_DECRYPT"}' >/dev/null
gcp_ready || { fail "could not create the emulator key"; summary; exit 1; }
xk_env_set XK_GCP_PROJECT "${PROJECT}"
xk_env_set XK_GCP_KEY_RING "${RING}"
xk_env_set XK_GCP_CRYPTO_KEY "${CKEY}"
info "key ready"

seal_battery
summary
