#!/usr/bin/env bash
# Test driver: OpenBao with a PKCS#11 seal (RSA-OAEP) and RustFS SSE-S3 on top of it.
# shellcheck disable=SC2015  # "A && pass || fail" is used on purpose: pass and fail never fail
#
#   run.sh softhsm                      full dry run against SoftHSM2 in the same image
#   run.sh probe                        relay up, `pkcs11-tool -L` (no login), relay down
#   run.sh yubihsm --pw-file FILE --auth-id HEX4 --domain N --key-id HEX4 [--key-id2 HEX4]
#                                       full run against the device with the limited
#                                       authentication key (password in FILE, mode 600)
#   run.sh clean [yubihsm opts]         remove test objects (device mode), containers, volumes
#
# Needs: docker with compose, curl, python3 (inline only), sha256sum, jq. Run it on the host that
# can reach the connector. Credentials live only in mode-600 files under the work directory and
# are never passed as arguments or printed. Every device object is created in the dedicated
# domain with the label prefix rustfsha-test- and is deleted at the end.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENC="$(cd "${HERE}/../.." && pwd)"
# shellcheck source=lib.sh
. "${HERE}/lib.sh"

MODE="${1:-}"
[ -n "${MODE}" ] && shift
BASE_OBJS="" PW_FILE="" AUTH_ID="" DOMAIN="" KEY_ID="" KEY_ID2=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pw-file) PW_FILE="$2" ;;
    --auth-id) AUTH_ID="$2" ;;
    --domain) DOMAIN="$2" ;;
    --key-id) KEY_ID="$2" ;;
    --key-id2) KEY_ID2="$2" ;;
    *) die "unknown option $1" ;;
  esac
  shift 2 || die "missing value"
done

case "${MODE}" in
  softhsm | yubihsm | probe | clean) ;;
  *) sed -n 2,12p "$0"; exit 2 ;;
esac

BASE="${RUSTFSHA_HSM_BASE:-${HOME}/rustfsha-hsm-20261212}"
WORK="${BASE}/run-${MODE}"
[ "${MODE}" = clean ] && [ -n "${KEY_ID}" ] && WORK="${BASE}/run-yubihsm"
[ "${MODE}" = probe ] && WORK="${BASE}/run-probe"
RESULTS="${WORK}/results"
RUN_UID="$(id -u)"
RUN_GID="$(id -g)"
export WORK RUN_UID RUN_GID BAO_PORT=18277 S3_PORT=18278 RELAY_PORT=12346 RELAY_BIND="${HSM_GATEWAY:-172.31.77.1}" HSM_SUBNET="${HSM_SUBNET:-172.31.77.0/24}"
export HSM_IMAGE="${HSM_IMAGE:-rustfsha-hsm-openbao:local}"
NET=rustfsha-hsm_default
BAO=rustfsha-hsm-openbao
KEY_LABEL="rustfsha-test-bao-root-key-rsa"
KEY_LABEL2="rustfsha-test-bao-root-key-rsa-2"
TOKEN_HDR="${WORK}/secrets/bao-token.hdr"
LOG_LIMIT="${LOG_LIMIT:-50}"
PKCS11_PLUGIN_IMAGE="${PKCS11_PLUGIN_IMAGE:-ghcr.io/openbao/openbao-plugin-kms-pkcs11:v0.2.1@sha256:babba58243c7db7ffb9b906e25f35643704e8814792f5b678b3c215acba284f5}"
YUBI_LIB=/opt/yubihsm/lib/pkcs11/yubihsm_pkcs11.so
SOFT_LIB=/usr/lib/softhsm/libsofthsm2.so

if [ "${MODE}" = yubihsm ]; then
  [ -r "${PW_FILE}" ] && [ -n "${AUTH_ID}" ] && [ -n "${DOMAIN}" ] && [ -n "${KEY_ID}" ] \
    || die "yubihsm mode needs --pw-file, --auth-id, --domain and --key-id"
  [ "$(stat -c %a "${PW_FILE}")" = 600 ] || die "the password file must be mode 600"
  case "${KEY_ID}${KEY_ID2}${AUTH_ID}" in *[!0-9a-fA-F]*) die "ids are 4 hex digits, no 0x" ;; esac
  LIB="${YUBI_LIB}"
  OAEP_HASH="${OAEP_HASH:-sha256}"
  TOKEN_SEL='token_label = "YubiHSM"'
else
  LIB="${SOFT_LIB}"
  # SoftHSM2 implements RSA-OAEP with SHA-1 only; OpenBao's default is SHA-256.
  OAEP_HASH="${OAEP_HASH:-sha1}"
  TOKEN_SEL='token_label = "bao-seal"'
  KEY_ID="${KEY_ID:-7e58}"
  KEY_ID2="${KEY_ID2:-7e59}"
fi

mkdir -p "${WORK}/conf" "${WORK}/secrets/hsm" "${WORK}/secrets/rustfs" "${WORK}/secrets/kms" "${RESULTS}" "${WORK}/data"
chmod 700 "${WORK}" "${WORK}/secrets" "${WORK}/secrets/hsm" "${WORK}/secrets/rustfs" "${WORK}/secrets/kms"
SUMMARY="${RESULTS}/summary.txt"
: >"${SUMMARY}"

dc() { docker compose -f "${HERE}/docker-compose.yml" --profile rustfs --profile relay "$@"; }

# ---------------------------------------------------------------- device access helpers
conf_pkcs11() {
  printf 'connector = http://%s:%s\n' "${RELAY_BIND}" "${RELAY_PORT}" >"${WORK}/conf/yubihsm_pkcs11.conf"
}

# seal_block <key label> <key id> [disabled]
seal_block() {
  printf 'seal "pkcs11" {\n  lib       = "%s"\n  %s\n  key_label = "%s"\n  key_id    = "0x%s"\n  mechanism = "RSA_PKCS_OAEP"\n  rsa_oaep_hash = "%s"\n' \
    "${LIB}" "${TOKEN_SEL}" "$1" "$2" "${OAEP_HASH}"
  [ -z "${3:-}" ] || printf '  disabled  = "true"\n'
  printf '}\n'
}

# write_bao_conf <seal blocks text>
write_bao_conf() {
  cat >"${WORK}/conf/openbao.hcl" <<EOF
ui            = false
disable_mlock = true
api_addr      = "https://openbao:8200"
cluster_addr  = "https://openbao:8201"

storage "raft" {
  path    = "/openbao/file"
  node_id = "rustfsha-hsm-1"
}

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_cert_file = "/certs/tls.crt"
  tls_key_file  = "/certs/tls.key"
  tls_min_version = "tls12"
}

# From OpenBao 2.7 the pkcs11 seal is not built in. It is the kms-pkcs11 plugin, pulled once from
# its OCI image (pinned by digest) into the plugin volume; the container needs egress to ghcr.io
# on the first start. The module settings go to the plugin process through env.
plugin_directory     = "/openbao/plugins"
plugin_auto_download = true

plugin "kms" "pkcs11" {
  image = "${PKCS11_PLUGIN_IMAGE}"
  env   = [
    "LD_PRELOAD=/opt/yubihsm/lib/stackshim.so",
    "LD_LIBRARY_PATH=/opt/yubihsm/lib",
    "YUBIHSM_PKCS11_CONF=/etc/yubihsm_pkcs11.conf",
    "SOFTHSM2_CONF=/softhsm/softhsm2.conf",
  ]
}

$1
EOF
}

# The PKCS#11 PIN. Device: authentication key id (4 hex digits) followed by the password.
# SoftHSM2: a random PIN. Written to a mode-600 file, never printed or passed as an argument.
make_pin() {
  ( umask 077
    if [ "${MODE}" = yubihsm ]; then
      printf '%s%s' "${AUTH_ID}" "$(cat "${PW_FILE}")" >"${WORK}/secrets/hsm/pin"
    elif [ ! -s "${WORK}/secrets/hsm/pin" ]; then
      openssl rand -hex 6 | tr -d '\n' >"${WORK}/secrets/hsm/pin"
      openssl rand -hex 8 | tr -d '\n' >"${WORK}/secrets/hsm/so-pin"
    fi )
}

# Run a command in a throwaway container of the image on the project network, as the invoking
# user, with the module configuration, the softhsm volume and the PIN file available.
in_img() {
  docker run --rm --network "${NET}" --user "${RUN_UID}:${RUN_GID}" --cap-drop ALL \
    -e SOFTHSM2_CONF=/softhsm/softhsm2.conf -e YUBIHSM_PKCS11_CONF=/etc/yubihsm_pkcs11.conf -e HOME=/tmp \
    -v "${WORK}/conf/yubihsm_pkcs11.conf:/etc/yubihsm_pkcs11.conf:ro" \
    -v "${WORK}/secrets/hsm:/run/hsm:ro" -v rustfsha-hsm_softhsm:/softhsm \
    --entrypoint sh "${HSM_IMAGE}" -c "$@"
}

# ysh <yubihsm-shell arguments>: a session with the limited authentication key. The password is
# read by the shell from the mounted file, so it is never an argument.
ysh() {
  docker run --rm --network "${NET}" --user "${RUN_UID}:${RUN_GID}" --cap-drop ALL \
    -v "${PW_FILE}:/run/pw:ro" --entrypoint /opt/yubihsm/bin/yubihsm-shell "${HSM_IMAGE}" \
    -C "http://${RELAY_BIND}:${RELAY_PORT}" --authkey "0x${AUTH_ID}" -p /run/pw "$@"
}
# sp11 <pkcs11-tool arguments>: SoftHSM2 only (dry run). The PIN is a random value for a
# throwaway software token and appears in this container's arguments; the device path never
# does that (it uses ysh and the password file).
sp11() {
  docker run --rm --network "${NET}" --user "${RUN_UID}:${RUN_GID}" --cap-drop ALL -e HOME=/tmp \
    -e SOFTHSM2_CONF=/softhsm/softhsm2.conf -v "${WORK}/secrets/hsm:/run/hsm:ro" -v rustfsha-hsm_softhsm:/softhsm \
    --entrypoint sh "${HSM_IMAGE}" -c 'pin="$(cat /run/hsm/pin)"; exec pkcs11-tool --module '"${SOFT_LIB}"' --login --pin "$pin" "$@"' sh "$@"
}

relay_up() {
  [ "${MODE}" = softhsm ] && return 0
  dc up -d --no-deps relay >/dev/null 2>&1 || return 1
  for _ in $(seq 1 20); do
    docker run --rm --network "${NET}" --entrypoint sh "${HSM_IMAGE}" -c "curl -fsS -m 2 http://${RELAY_BIND}:${RELAY_PORT}/connector/status" >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  return 1
}
relay_down() {
  [ "${MODE}" = softhsm ] && return 0
  docker rm -f rustfsha-hsm-relay >/dev/null 2>&1 || true
}

# Device audit log fill from the unauthenticated device info: "used total" or "na na".
log_fill() {
  [ "${MODE}" = softhsm ] && { echo "na na"; return 0; }
  local out
  out="$(docker run --rm --network "${NET}" --user "${RUN_UID}:${RUN_GID}" --cap-drop ALL --entrypoint /opt/yubihsm/bin/yubihsm-shell "${HSM_IMAGE}" \
    -C "http://${RELAY_BIND}:${RELAY_PORT}" -a get-device-info 2>/dev/null | sed -n 's/^Log used:[[:space:]]*\([0-9]*\)\/\([0-9]*\).*/\1 \2/p')"
  echo "${out:-na na}"
}
# check_log <label>: records the fill level; stops the run when it reaches LOG_LIMIT.
check_log() {
  local f u
  f="$(log_fill)"
  u="${f% *}"
  info "device audit log after ${1}: ${f% *}/${f#* }"
  echo "log ${1}: ${f% *}/${f#* }" >>"${RESULTS}/log-fill.txt"
  if [ "${u}" != na ] && [ "${u}" -ge "${LOG_LIMIT}" ]; then
    fail "audit log at ${u}, limit ${LOG_LIMIT}: stopping so the owner can save and advance the log"
    exit 3
  fi
}

# Session number the device hands out to a new session (the lowest free number), via the
# limited key. Prints the number, or na.
session_probe() {
  [ "${MODE}" = softhsm ] && { echo na; return 0; }
  local out
  out="$(ysh -a list-objects 2>&1 >/dev/null | sed -n 's/.*Created session \([0-9]*\).*/\1/p' | head -1)"
  echo "${out:-na}"
}

keypair() { # keypair <label> <id>: RSA-2048 decrypt-only pair in the dedicated domain
  if [ "${MODE}" = yubihsm ]; then
    ysh -a generate-asymmetric-key -i "0x$2" -l "$1" -d "${DOMAIN}" -c decrypt-oaep -A rsa2048 >/dev/null 2>&1
  else
    sp11 --keypairgen --key-type rsa:2048 --label "$1" --id "$2" --usage-decrypt >/dev/null 2>&1
  fi
}
list_objs() {
  if [ "${MODE}" = yubihsm ]; then ysh -a list-objects 2>&1; else sp11 --list-objects 2>&1; fi
}
count_objs() {
  if [ "${MODE}" = yubihsm ]; then list_objs | sed -n 's/^Found \([0-9]*\) object.*/\1/p' | head -1
  else list_objs | grep -c -E 'Private Key Object|Public Key Object' || true; fi
}
delete_key() { # delete_key <id>
  if [ "${MODE}" = yubihsm ]; then
    ysh -a delete-object -i "0x$1" -t asymmetric-key >/dev/null 2>&1
  else
    sp11 --delete-object --type privkey --id "$1" >/dev/null 2>&1
    sp11 --delete-object --type pubkey --id "$1" >/dev/null 2>&1
  fi
}

# ---------------------------------------------------------------- OpenBao helpers
bcurl() { curl --cacert "${WORK}/secrets/tls/ca.crt" "$@"; }
# A throwaway CA and a server certificate for the OpenBao listener (RustFS refuses plain HTTP
# for Vault Transit outside development mode). Keys stay in the mode-700 work directory.
make_tls() {
  local t="${WORK}/secrets/tls"
  [ -s "${t}/tls.crt" ] && return 0
  mkdir -p "${t}"
  ( umask 077
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "${t}/ca.key" -out "${t}/ca.crt" -days 3 -subj "/CN=rustfsha-hsm-test-ca" >/dev/null 2>&1
    openssl req -newkey rsa:2048 -nodes -keyout "${t}/tls.key" -out "${t}/tls.csr" -subj "/CN=openbao" >/dev/null 2>&1
    printf 'subjectAltName=DNS:openbao,DNS:localhost,IP:127.0.0.1\n' >"${t}/san.ext"
    openssl x509 -req -in "${t}/tls.csr" -CA "${t}/ca.crt" -CAkey "${t}/ca.key" -CAcreateserial -out "${t}/tls.crt" -days 3 -extfile "${t}/san.ext" >/dev/null 2>&1 )
  [ -s "${t}/tls.crt" ]
}
wait_active() { # the node answers the health endpoint with 200 once it is the active leader
  for _ in $(seq 1 100); do
    [ "$(bcurl -s -o /dev/null -w '%{http_code}' "https://127.0.0.1:${BAO_PORT}/v1/sys/health" 2>/dev/null)" = 200 ] && return 0
    sleep 0.2
  done
  return 1
}
status_json() { bcurl -s -m 2 "https://127.0.0.1:${BAO_PORT}/v1/sys/seal-status" 2>/dev/null || true; }
jget() { python3 -I -c 'import json,sys
try:
    d=json.load(sys.stdin); print(d.get(sys.argv[1], ""))
except Exception:
    print("")' "$1"; }
# wait_unsealed <timeout s>: prints elapsed ms when sealed=false, returns 1 on timeout/exit.
wait_unsealed() {
  local t0 t1 s
  t0="$(now_ms)"
  while :; do
    s="$(status_json | jget sealed)"
    if [ "${s}" = False ]; then t1="$(now_ms)"; echo $((t1 - t0)); return 0; fi
    [ "$(docker inspect -f '{{.State.Running}}' "${BAO}" 2>/dev/null)" = true ] || return 1
    [ $(($(now_ms) - t0)) -lt $(($1 * 1000)) ] || return 1
    sleep 0.05
  done
}
wait_api() { # wait until the API answers at all (sealed or not)
  for _ in $(seq 1 100); do [ -n "$(status_json)" ] && return 0; sleep 0.2; done
  return 1
}
api() { # api <METHOD> <path> [json data from stdin]
  bcurl -fsS -m 10 -H "@${TOKEN_HDR}" -X "$1" --data-binary @- "https://127.0.0.1:${BAO_PORT}/v1/$2" 2>>"${RESULTS}/api-errors.log"
}
api0() { bcurl -fsS -m 10 -H "@${TOKEN_HDR}" -X "$1" "https://127.0.0.1:${BAO_PORT}/v1/$2" 2>>"${RESULTS}/api-errors.log"; }

bao_up() { dc up -d --no-deps openbao >/dev/null 2>&1; }
bao_restart() { docker restart "${BAO}" >/dev/null 2>&1; }

# ---------------------------------------------------------------- S3 helpers
S3CFG="${WORK}/aws-config"
s3() { # s3 <aws args...>; files under ${WORK}/data are /work
  docker run --rm --network "${NET}" --user "${RUN_UID}:${RUN_GID}" --cap-drop ALL -e HOME=/tmp \
    -v "${WORK}/secrets/rustfs:/run/secrets:ro" -v "${S3CFG}:/aws-config:ro" -v "${WORK}/data:/work" -w /work \
    -e AWS_CONFIG_FILE=/aws-config -e AWS_EC2_METADATA_DISABLED=true -e AWS_MAX_ATTEMPTS=1 --entrypoint sh "${AWSCLI_IMAGE}" -c \
    'AWS_ACCESS_KEY_ID="$(cat /run/secrets/root-access-key)" AWS_SECRET_ACCESS_KEY="$(cat /run/secrets/root-secret-key)" exec aws --cli-connect-timeout 5 --cli-read-timeout 30 --endpoint-url http://rustfs:9000 "$@"' sh "$@"
}

# ---------------------------------------------------------------- phases
prepare() {
  conf_pkcs11
  make_pin
  make_tls || die "could not create the test certificates"
  ( umask 077
    [ -s "${WORK}/secrets/rustfs/root-access-key" ] || printf 'rfs%s' "$(openssl rand -hex 8)" >"${WORK}/secrets/rustfs/root-access-key"
    [ -s "${WORK}/secrets/rustfs/root-secret-key" ] || openssl rand -hex 24 | tr -d '\n' >"${WORK}/secrets/rustfs/root-secret-key"
    printf '[default]\nregion = us-east-1\ns3 =\n  addressing_style = path\n  multipart_threshold = 8MB\n  multipart_chunksize = 8MB\n' >"${S3CFG}"
    printf 'user = "%s:%s"\naws-sigv4 = "aws:amz:us-east-1:s3"\n' "$(cat "${WORK}/secrets/rustfs/root-access-key")" \
      "$(cat "${WORK}/secrets/rustfs/root-secret-key")" >"${WORK}/secrets/curl-s3.cfg" )
  dc up --no-start openbao >/dev/null 2>&1 || die "cannot create the project network and volumes"
  local v owner
  for v in bao-data rustfs-data softhsm plugins; do
    owner="$(docker run --rm --user root --entrypoint sh -v "rustfsha-hsm_${v}:/v" "${HSM_IMAGE}" -c "chown -R ${RUN_UID}:${RUN_GID} /v && stat -c %u:%g /v" 2>&1 | tail -1)"
    [ "${owner}" = "${RUN_UID}:${RUN_GID}" ] || die "volume ${v} is not owned by ${RUN_UID}:${RUN_GID} (${owner})"
  done
}

softhsm_setup() {
  docker run --rm --user "${RUN_UID}:${RUN_GID}" -e HOME=/tmp -v rustfsha-hsm_softhsm:/softhsm -v "${WORK}/secrets/hsm:/run/hsm:ro" \
    --entrypoint sh "${HSM_IMAGE}" -c '
    mkdir -p /softhsm/tokens
    printf "directories.tokendir = /softhsm/tokens\nobjectstore.backend = file\nlog.level = ERROR\n" >/softhsm/softhsm2.conf
    export SOFTHSM2_CONF=/softhsm/softhsm2.conf
    softhsm2-util --init-token --free --label bao-seal --so-pin "$(cat /run/hsm/so-pin)" --pin "$(cat /run/hsm/pin)" >/dev/null' \
    || die "SoftHSM2 token setup failed"
}

# hsm_cut / hsm_restore: make the PKCS#11 device unreachable for OpenBao, inside this project only.
hsm_cut() {
  if [ "${MODE}" = yubihsm ]; then relay_down
  else docker run --rm --user "${RUN_UID}:${RUN_GID}" -v rustfsha-hsm_softhsm:/softhsm --entrypoint sh "${HSM_IMAGE}" -c 'mv /softhsm/tokens /softhsm/tokens.off'; fi
}
hsm_restore() {
  if [ "${MODE}" = yubihsm ]; then relay_up
  else docker run --rm --user "${RUN_UID}:${RUN_GID}" -v rustfsha-hsm_softhsm:/softhsm --entrypoint sh "${HSM_IMAGE}" -c 'mv /softhsm/tokens.off /softhsm/tokens'; fi
}

bootstrap_bao() {
  local pol
  api POST sys/mounts/transit <<<'{"type":"transit"}' >/dev/null
  api POST sys/mounts/secret <<<'{"type":"kv","options":{"version":"2"}}' >/dev/null
  api POST sys/auth/approle <<<'{"type":"approle"}' >/dev/null
  api POST transit/keys/rustfs-sse <<<'{"type":"aes256-gcm96"}' >/dev/null
  pol="$(python3 -I -c 'import json,sys; print(json.dumps({"policy": sys.stdin.read().replace("@KEY@", "rustfs-sse")}))' <"${ENC}/openbao/policies/rustfs-writer.hcl")"
  api PUT sys/policies/acl/rustfs-writer <<<"${pol}" >/dev/null
  api POST auth/approle/role/rustfs-writer <<<'{"token_policies":"rustfs-writer","token_ttl":"1h","token_max_ttl":"24h","secret_id_ttl":0}' >/dev/null
  KMS_ROLE_ID="$(api0 GET auth/approle/role/rustfs-writer/role-id | jget_path data.role_id)"
  ( umask 077; api POST auth/approle/role/rustfs-writer/secret-id <<<'{}' | jget_path data.secret_id | tr -d '\n' >"${WORK}/secrets/kms/secret-id" )
  export KMS_ROLE_ID
  [ -n "${KMS_ROLE_ID}" ] && [ -s "${WORK}/secrets/kms/secret-id" ]
}
jget_path() { python3 -I -c 'import json,sys
d=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d=d.get(k, {}) if isinstance(d, dict) else {}
print(d if not isinstance(d, dict) else "")' "$1"; }

t1_seal() {
  echo "== 1. OpenBao initializes with the seal key in the device and auto-unseals after restart"
  [ "${MODE}" = yubihsm ] && relay_up
  keypair "${KEY_LABEL}" "${KEY_ID}" || { fail "could not create the seal key pair"; return 1; }
  pass "seal key pair ${KEY_LABEL} (id ${KEY_ID}) created in the device"
  info "objects now visible to the test key: $(count_objs)"
  write_bao_conf "$(seal_block "${KEY_LABEL}" "${KEY_ID}")"
  bao_up
  wait_api || { fail "OpenBao did not start"; docker logs "${BAO}" 2>&1 | tail -5; return 1; }
  check_eq "not initialized yet" False "$(status_json | jget initialized)"
  ( umask 077; bcurl -fsS -m 30 -X PUT -d '{"recovery_shares":1,"recovery_threshold":1}' "https://127.0.0.1:${BAO_PORT}/v1/sys/init" >"${WORK}/secrets/init.json" )
  [ -s "${WORK}/secrets/init.json" ] || { fail "init failed"; docker logs "${BAO}" 2>&1 | tail -5; return 1; }
  ( umask 077
    printf 'X-Vault-Token: %s\n' "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["root_token"])' "${WORK}/secrets/init.json")" >"${TOKEN_HDR}"
    python3 -I -c 'import json,sys; print(json.dumps({"key": json.load(open(sys.argv[1]))["recovery_keys_base64"][0], "migrate": True}))' "${WORK}/secrets/init.json" >"${WORK}/secrets/migrate.json" )
  local ms
  ms="$(wait_unsealed 60)" || { fail "OpenBao is not unsealed after init"; return 1; }
  check_eq "unsealed after init, without an unseal key" False "$(status_json | jget sealed)"
  check_eq "seal type" pkcs11 "$(status_json | jget type)"
  wait_active || info "OpenBao is not active yet"
  bootstrap_bao && pass "Transit key, KV, policy and AppRole created" || fail "bootstrap failed"
  api POST secret/data/probe <<<'{"data":{"value":"before-restart"}}' >/dev/null
  local runs="" i
  for i in 1 2 3 4 5; do
    bao_restart
    ms="$(wait_unsealed 90)" || { fail "run ${i}: OpenBao did not unseal after restart"; docker logs "${BAO}" 2>&1 | tail -3; return 1; }
    runs="${runs} ${ms}"
  done
  # shellcheck disable=SC2086  # intentional word splitting of the list of numbers
  info "restart-to-unsealed (ms):${runs}; median $(printf '%s\n' ${runs} | median_ms) ms"
  echo "unseal_ms:${runs}" >>"${RESULTS}/numbers.txt"
  pass "auto-unseal after restart (5 of 5)"
  check_eq "data written before the restarts is readable" before-restart "$(api0 GET secret/data/probe | jget_path data.data.value)"
  check_log "step 1"
}

t2_rustfs() {
  echo "== 2. RustFS with SSE-S3 through this OpenBao"
  local d="${WORK}/data" marker
  marker="RUSTFSHA-PLAINTEXT-MARKER-$(openssl rand -hex 8)"
  head -c 1048576 /dev/urandom >"${d}/small.bin"
  head -c 20971520 /dev/urandom >"${d}/big.bin"
  for _ in $(seq 1 4096); do printf '%s\n' "${marker}"; done >"${d}/marker.txt"
  dc up -d --no-deps rustfs >/dev/null 2>&1
  local ok=0
  for _ in $(seq 1 60); do
    curl -fsS -m 2 "http://127.0.0.1:${S3_PORT}/health/ready" >/dev/null 2>&1 && { ok=1; break; }
    sleep 1
  done
  [ "${ok}" = 1 ] || { fail "RustFS did not become ready"; docker logs rustfsha-hsm-rustfs 2>&1 | tail -5; return 1; }
  s3 s3api create-bucket --bucket enc >/dev/null 2>&1
  s3 s3api create-bucket --bucket plain >/dev/null 2>&1
  s3 s3api put-bucket-encryption --bucket enc \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null 2>&1 \
    && pass "bucket default encryption AES256 set" || fail "put-bucket-encryption failed"
  local f want got
  for f in small.bin big.bin marker.txt; do
    want="$(sha256sum "${d}/${f}" | cut -d' ' -f1)"
    s3 s3 cp "/work/${f}" "s3://enc/${f}" >/dev/null 2>&1
    s3 s3 cp "s3://enc/${f}" "/work/${f}.back" >/dev/null 2>&1
    got="$(sha256sum "${d}/${f}.back" 2>/dev/null | cut -d' ' -f1)"
    check_eq "SSE-S3 round trip ${f}" "${want}" "${got}"
    rm -f "${d}/${f}.back"
  done
  check_eq "HEAD reports ServerSideEncryption" AES256 "$(s3 s3api head-object --bucket enc --key small.bin --query ServerSideEncryption --output text 2>/dev/null)"
  s3 s3 cp /work/marker.txt s3://plain/marker.txt >/dev/null 2>&1
  local enc_hits plain_hits
  enc_hits="$(docker run --rm -v rustfsha-hsm_rustfs-data:/data:ro --entrypoint sh "${HSM_IMAGE}" -c "grep -rl '${marker}' /data 2>/dev/null | grep -c enc" || true)"
  plain_hits="$(docker run --rm -v rustfsha-hsm_rustfs-data:/data:ro --entrypoint sh "${HSM_IMAGE}" -c "grep -rl '${marker}' /data 2>/dev/null | grep -c plain" || true)"
  info "plaintext marker on disk: bucket without encryption ${plain_hits:-0} file(s), encrypted bucket ${enc_hits:-0} file(s)"
  [ "${enc_hits:-0}" = 0 ] && pass "the encrypted bucket's objects do not contain the plaintext marker on disk" || fail "marker found in the encrypted bucket's files"
  [ "${plain_hits:-0}" != 0 ] || info "inconclusive control: the marker is not visible in the unencrypted bucket's files either"
  check_log "step 2"
}

t5_latency() {
  echo "== 5. Latency, and the device is not on the data path"
  local before after n=200 i
  before="$(log_fill)"
  local pt='{"plaintext":"aGVsbG8gd29ybGQ="}' ct
  ct="$(api POST transit/encrypt/rustfs-sse <<<"${pt}" | jget_path data.ciphertext)"
  local enc dec
  enc="$(for ((i = 0; i < n; i++)); do bcurl -s -o /dev/null -w '%{time_total}\n' -H "@${TOKEN_HDR}" -X POST -d "${pt}" "https://127.0.0.1:${BAO_PORT}/v1/transit/encrypt/rustfs-sse"; done | stats)"
  dec="$(for ((i = 0; i < n; i++)); do bcurl -s -o /dev/null -w '%{time_total}\n' -H "@${TOKEN_HDR}" -X POST -d "{\"ciphertext\":\"${ct}\"}" "https://127.0.0.1:${BAO_PORT}/v1/transit/decrypt/rustfs-sse"; done | stats)"
  info "Transit encrypt: ${enc}"
  info "Transit decrypt: ${dec}"
  local put get
  put="$(for ((i = 0; i < 30; i++)); do curl -K "${WORK}/secrets/curl-s3.cfg" -s -o /dev/null -w '%{time_total}\n' -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' -T "${WORK}/data/small.bin" "http://127.0.0.1:${S3_PORT}/enc/lat-${i}"; done | stats)"
  get="$(for ((i = 0; i < 30; i++)); do curl -K "${WORK}/secrets/curl-s3.cfg" -s -o /dev/null -w '%{time_total}\n' "http://127.0.0.1:${S3_PORT}/enc/lat-${i}"; done | stats)"
  info "S3 PUT 1 MiB, SSE-S3: ${put}"
  info "S3 GET 1 MiB, SSE-S3: ${get}"
  printf 'transit_encrypt: %s\ntransit_decrypt: %s\ns3_put_1MiB: %s\ns3_get_1MiB: %s\n' "${enc}" "${dec}" "${put}" "${get}" >>"${RESULTS}/numbers.txt"
  after="$(log_fill)"
  if [ "${MODE}" = yubihsm ]; then
    check_eq "device audit-log counter unchanged over 400 Transit and 60 S3 operations (the device is not on the data path)" "${before}" "${after}"
  else
    info "audit-log counter: not applicable for SoftHSM2"
  fi
}

# s3_outcome <description> <aws args...>: record the result of one request without failing the run.
s3_outcome() {
  local desc="$1" out rc
  shift
  out="$(s3 "$@" 2>&1 | tr '\n' ' ' | cut -c1-230)"
  rc=$?
  info "${desc}: ${out:-ok}"
  return ${rc}
}

t3_outage() {
  echo "== 3. Device unreachable: what OpenBao and RustFS do"
  hsm_cut
  # (a) OpenBao already unsealed keeps serving.
  local d="${WORK}/data"
  s3 s3 cp /work/small.bin s3://enc/during-cut.bin >/dev/null 2>&1 && pass "device cut, OpenBao still unsealed: SSE PUT works (the barrier key is in memory)" || fail "PUT failed with OpenBao unsealed and the device cut"
  s3 s3 cp s3://enc/during-cut.bin "/work/dc.back" >/dev/null 2>&1
  check_eq "device cut, OpenBao unsealed: SSE GET works" "$(sha256sum "${d}/small.bin" | cut -d' ' -f1)" "$(sha256sum "${d}/dc.back" 2>/dev/null | cut -d' ' -f1)"
  rm -f "${d}/dc.back"
  # (b) OpenBao restarts while the device is cut.
  bao_restart
  sleep 8
  local running sealed
  running="$(docker inspect -f '{{.State.Running}}' "${BAO}" 2>/dev/null)"
  sealed="$(status_json | jget sealed)"
  if [ "${running}" != true ]; then
    pass "device cut: OpenBao exits instead of unsealing ($(docker logs "${BAO}" 2>&1 | grep -iE 'error|fail' | tail -1 | cut -c1-200))"
  elif [ "${sealed}" = True ]; then
    pass "device cut: OpenBao stays sealed"
  else
    fail "device cut: OpenBao is unsealed (sealed='${sealed}')"
  fi
  # What RustFS does now.
  s3_outcome "RustFS PUT to the encrypted bucket" s3 cp /work/small.bin s3://enc/while-down.bin
  s3_outcome "RustFS GET of an encrypted object" s3 cp s3://enc/small.bin /work/down.back
  s3_outcome "RustFS GET of an unencrypted object" s3 cp s3://plain/marker.txt /work/down2.back
  s3_outcome "RustFS PUT to the unencrypted bucket" s3 cp /work/small.bin s3://plain/while-down.bin
  rm -f "${WORK}/data/down.back" "${WORK}/data/down2.back"
  # (c) device back.
  hsm_restore || { fail "could not restore the device path"; return 1; }
  if [ "$(docker inspect -f '{{.State.Running}}' "${BAO}" 2>/dev/null)" != true ]; then bao_up; fi
  docker restart "${BAO}" >/dev/null 2>&1
  local ms
  ms="$(wait_unsealed 90)" && pass "device back: OpenBao unseals again (${ms} ms)" || { fail "OpenBao did not unseal after the device came back"; return 1; }
  check_eq "data intact after the outage" before-restart "$(api0 GET secret/data/probe | jget_path data.data.value)"
  # RustFS keeps its Vault client across the OpenBao restart; poll for the first good read and
  # report how long it took, so a slow recovery shows up as a number and not as a failure.
  local t0 waited=0 act
  t0="$(now_ms)"
  if wait_active; then act=$(($(now_ms) - t0)); else act="timeout"; fi
  info "OpenBao health endpoint answers 200 (active) ${act} ms after it reported unsealed"
  t0="$(now_ms)"
  while :; do
    s3 s3 cp s3://enc/small.bin /work/after.back >/dev/null 2>&1 && break
    [ $(($(now_ms) - t0)) -lt 60000 ] || break
    sleep 1
  done
  waited=$(($(now_ms) - t0))
  info "first good encrypted read ${waited} ms after OpenBao reported unsealed (3 s settle not included)"
  check_eq "RustFS reads the encrypted object again without a restart" "$(sha256sum "${WORK}/data/small.bin" | cut -d' ' -f1)" "$(sha256sum "${WORK}/data/after.back" 2>/dev/null | cut -d' ' -f1)"
  rm -f "${WORK}/data/after.back"
  check_log "step 3"
}

t4_rotation() {
  echo "== 4. Seal key rotation (seal migration to a second key)"
  [ -n "${KEY_ID2}" ] || { info "no second key id given: skipped"; return 0; }
  keypair "${KEY_LABEL2}" "${KEY_ID2}" || { fail "could not create the second key pair"; return 1; }
  pass "second key pair ${KEY_LABEL2} (id ${KEY_ID2}) created"
  # Two pkcs11 seal blocks cannot be loaded together (the second one fails with
  # CKR_CRYPTOKI_ALREADY_INITIALIZED), so the move to the new key goes through Shamir.
  local ms
  docker stop "${BAO}" >/dev/null 2>&1
  write_bao_conf "$(seal_block "${KEY_LABEL}" "${KEY_ID}" disabled)"
  bao_up
  wait_api || { fail "OpenBao did not start with the old seal disabled"; docker logs "${BAO}" 2>&1 | tail -4; return 1; }
  bcurl -fsS -m 20 -X PUT -d "@${WORK}/secrets/migrate.json" "https://127.0.0.1:${BAO_PORT}/v1/sys/unseal" >/dev/null 2>&1 || info "unseal -migrate (auto to Shamir) answered with an error"
  ms="$(wait_unsealed 60)" && pass "migration 1: device seal to Shamir completed (${ms} ms)" || { fail "migration 1 did not complete"; docker logs "${BAO}" 2>&1 | tail -6 | cut -c1-200; return 1; }
  docker stop "${BAO}" >/dev/null 2>&1
  write_bao_conf "$(seal_block "${KEY_LABEL2}" "${KEY_ID2}")"
  bao_up
  wait_api || { fail "OpenBao did not start with the new seal"; docker logs "${BAO}" 2>&1 | tail -4; return 1; }
  bcurl -fsS -m 20 -X PUT -d "@${WORK}/secrets/migrate.json" "https://127.0.0.1:${BAO_PORT}/v1/sys/unseal" >/dev/null 2>&1 || info "unseal -migrate (Shamir to the new key) answered with an error"
  ms="$(wait_unsealed 60)" && pass "migration 2: Shamir to the new device key completed (${ms} ms)" || { fail "migration 2 did not complete"; docker logs "${BAO}" 2>&1 | tail -6 | cut -c1-200; return 1; }
  docker stop "${BAO}" >/dev/null 2>&1
  bao_up
  ms="$(wait_unsealed 90)" && pass "new key only: OpenBao auto-unseals (${ms} ms)" || { fail "no auto-unseal with the new key only"; return 1; }
  # The old key must no longer matter: delete it, restart, unseal.
  delete_key "${KEY_ID}" && pass "old seal key deleted from the device" || fail "could not delete the old key"
  docker restart "${BAO}" >/dev/null 2>&1
  ms="$(wait_unsealed 90)" && pass "OpenBao auto-unseals with the old key gone (${ms} ms)" || fail "OpenBao cannot unseal without the old key"
  check_eq "data intact after the rotation" before-restart "$(api0 GET secret/data/probe | jget_path data.data.value)"
  check_log "step 4"
}

t6_sessions_marker() { # t6_sessions_marker <label>
  local n
  n="$(session_probe)"
  info "session number handed to a new session (${1}): ${n}"
  echo "session ${1}: ${n}" >>"${RESULTS}/numbers.txt"
}

final_cleanup() {
  echo "== 7. Removal of every test object and of the test project"
  if [ "${MODE}" = yubihsm ]; then
    relay_up
    local id
    for id in "${KEY_ID}" "${KEY_ID2}"; do [ -z "${id}" ] || delete_key "${id}"; done
    info "objects visible to the test key after deletion: $(count_objs)"
    list_objs | sed 's/^/      /' | head -5
    local left
    left="$(count_objs)"
    check_eq "the test key sees the same objects as before the run (no test object is left)" "${BASE_OBJS:-0}" "${left:-x}"
    check_log "cleanup"
    relay_down
  else
    info "SoftHSM2: the token lives in the project's volume and goes with it"
  fi
  dc down -v --remove-orphans >/dev/null 2>&1
  docker rm -f rustfsha-hsm-relay >/dev/null 2>&1 || true
  pass "containers, volumes and network of the project removed"
  [ "${MODE}" != yubihsm ] || rm -f "${WORK}/secrets/hsm/pin"
}

# ---------------------------------------------------------------- main
case "${MODE}" in
  probe)
    prepare
    before="$(log_fill)"
    relay_up || die "relay did not come up"
    info "before: log ${before}"
    dbg=()
    [ -z "${P11_DEBUG:-}" ] || dbg=(-e YUBIHSM_PKCS11_DBG=1)
    docker run --rm --network "${NET}" --user "${RUN_UID}:${RUN_GID}" --cap-drop ALL -e YUBIHSM_PKCS11_CONF=/etc/yubihsm_pkcs11.conf "${dbg[@]}" \
      -v "${WORK}/conf/yubihsm_pkcs11.conf:/etc/yubihsm_pkcs11.conf:ro" --entrypoint pkcs11-tool "${HSM_IMAGE}" --module "${YUBI_LIB}" -L
    info "after: log $(log_fill)"
    relay_down
    dc down -v --remove-orphans >/dev/null 2>&1
    ;;
  clean)
    prepare
    final_cleanup
    ;;
  softhsm | yubihsm)
    prepare
    [ -n "${KEEP:-}" ] || trap 'final_cleanup' EXIT
    [ "${MODE}" = softhsm ] && softhsm_setup
    if [ "${MODE}" = yubihsm ]; then
      relay_up || die "relay did not come up"
      echo "== 0. Starting state"
      check_log "start"
      BASE_OBJS="$(count_objs)"
      info "objects visible to the test key before: ${BASE_OBJS}"
      t6_sessions_marker before
    fi
    # STEPS selects phases (default all, in this order); useful while debugging the harness.
    want() { case " ${STEPS:-t1 t2 t5 t3 t4} " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
    t1_seal || { summary; exit 1; }
    t6_sessions_marker "OpenBao unsealed, just after init"
    want t2 && t2_rustfs
    want t5 && t5_latency
    sleep "${IDLE_SECONDS:-40}"
    t6_sessions_marker "OpenBao unsealed, idle ${IDLE_SECONDS:-40} s"
    want t3 && t3_outage
    want t4 && t4_rotation
    docker stop "${BAO}" >/dev/null 2>&1
    t6_sessions_marker "OpenBao stopped"
    summary
    ;;
esac
