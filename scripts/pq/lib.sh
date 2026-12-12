#!/usr/bin/env bash
# Shared helpers for the verification scripts. Source this file, do not run it.
# shellcheck disable=SC2034  # variables are used by the scripts that source this file

PQ_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENC_DIR="$(cd "${PQ_LIB_DIR}/../../deploy/encryption" && pwd)"

# Tools image: OpenSSL 3.5 (ML-KEM capable client and s_server), curl built on
# OpenSSL 3.5, tcpdump and tshark. Pinned by digest.
TOOLS_IMAGE="${TOOLS_IMAGE:-nicolaka/netshoot@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a}"
AWSCLI_IMAGE="${AWSCLI_IMAGE:-amazon/aws-cli:2.34.0}"

PQ_PASS=0
PQ_FAIL=0

pass() { echo "PASS: $*"; PQ_PASS=$((PQ_PASS + 1)); }
fail() { echo "FAIL: $*"; PQ_FAIL=$((PQ_FAIL + 1)); }
info() { echo "      $*"; }

# check <description> <expected> <actual>: PASS when equal.
check_eq() {
  if [ "$2" = "$3" ]; then pass "$1 (got: $3)"; else fail "$1 (expected: $2, got: $3)"; fi
}

summary() {
  echo "----"
  echo "passed: ${PQ_PASS}  failed: ${PQ_FAIL}"
  [ "${PQ_FAIL}" -eq 0 ]
}

# Load the stack configuration written by stack.sh (.env). Credentials stay in
# files and are never echoed.
load_env() {
  if [ -f "${ENC_DIR}/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    . "${ENC_DIR}/.env"
    set +a
  fi
  ENC_PROJECT="${COMPOSE_PROJECT_NAME:-rustfsha-enc}"
  ENC_NET="${ENC_PROJECT}_default"
}

# tool <docker run args...> -- <command...>: run in the tools image on the stack network.
tools() {
  docker run --rm --network "${ENC_NET}" -v "${ENC_DIR}/certs:/certs:ro" "${TOOLS_IMAGE}" "$@"
}

# negotiated_group <host> <port> <groups> [extra s_client args]: print the TLS
# group the server selected, or NONE when the handshake failed.
negotiated_group() {
  local host="$1" port="$2" groups="$3"
  shift 3
  local out
  out="$(tools sh -c "echo | openssl s_client -connect ${host}:${port} -servername ${host} -CAfile /certs/ca/ca.crt -groups '${groups}' $* 2>&1" || true)"
  if echo "${out}" | grep -q 'Negotiated TLS1.3 group:'; then
    echo "${out}" | sed -n 's/.*Negotiated TLS1.3 group: *//p' | head -1
  elif echo "${out}" | grep -q 'Peer Temp Key:'; then
    echo "${out}" | sed -n 's/.*Peer Temp Key: *\([^,]*\).*/\1/p' | head -1
  else
    echo NONE
  fi
}

# tls_version <host> <port> [extra s_client args]
tls_version() {
  local host="$1" port="$2"
  shift 2
  tools sh -c "echo | openssl s_client -connect ${host}:${port} -servername ${host} -CAfile /certs/ca/ca.crt $* 2>&1" \
    | sed -n 's/^ *Protocol *: *//p' | head -1
}

# s3 <host[:port]> <aws args...>: run the AWS CLI against host (default port 9000) on the stack network with the
# root credentials read from the secrets files (never placed in the command line).
# SSE_C_KEY_FILE (raw 32 bytes) is mounted when set.
s3() {
  local host="$1"
  shift
  case "${host}" in *:*) ;; *) host="${host}:9000" ;; esac
  local scheme="${ENC_SCHEME:-https}" cfg
  cfg="$(mktemp)"
  printf '[default]\nregion = us-east-1\ns3 =\n  addressing_style = path\n' >"${cfg}"
  docker run --rm --network "${ENC_NET}" \
    -v "${ENC_DIR}/secrets/root:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" -v "${cfg}:/aws-config:ro" \
    -v "${PQ_WORKDIR:-${PWD}}:/work" -w /work \
    -e AWS_CONFIG_FILE=/aws-config -e AWS_CA_BUNDLE=/ca/ca.crt -e AWS_EC2_METADATA_DISABLED=true \
    --entrypoint sh "${AWSCLI_IMAGE}" -c \
    'AWS_ACCESS_KEY_ID="$(cat /run/secrets/root-access-key)" AWS_SECRET_ACCESS_KEY="$(cat /run/secrets/root-secret-key)" exec aws --endpoint-url "$0" "$@"' \
    "${scheme}://${host}" "$@"
  local rc=$?
  rm -f "${cfg}"
  return ${rc}
}

# adminapi <host> <METHOD> <path-and-query> [curl args]: SigV4-signed request to the RustFS
# admin API (service name s3, region us-east-1) with the root credentials.
adminapi() {
  local host="$1" method="$2" path="$3"
  shift 3
  case "${host}" in *:*) ;; *) host="${host}:9000" ;; esac
  docker run --rm --network "${ENC_NET}" -v "${ENC_DIR}/secrets/root:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" \
    "${TOOLS_IMAGE}" sh -c \
    'curl -sS --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" --user "$(cat /run/secrets/root-access-key):$(cat /run/secrets/root-secret-key)" -X "$1" "$2" "${@:3}"' \
    sh "${method}" "${ENC_SCHEME:-https}://${host}${path}" "$@"
}
