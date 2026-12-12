#!/usr/bin/env bash
# Control script for the encrypted RustFS HA stacks.
#
#   ./stack.sh init                      certificates, secrets, .env (idempotent)
#   ./stack.sh up readonly|distributed   start a stack with the current switches
#   ./stack.sh stop | down | ps | logs [service]
#   ./stack.sh mode readonly|distributed classical|hybrid|strict   recreate only HAProxy with that TLS mode
#   ./stack.sh env                       print endpoints and the client options for the current switches
#   ./stack.sh reader-user                create a read-only IAM user (secrets/reader/) for clients of the replicas
#   ./stack.sh bucket <name>             create a bucket and, for ENC_SSE=sse-s3, enable default encryption
#
# The three switches (environment variables, or edit .env):
#   ENC_SCHEME    https | http
#   ENC_TLS_MODE  classical | hybrid | strict
#   ENC_SSE       off | sse-s3 | sse-c
#   ENC_KMS_HA=1  three-node OpenBao (raft, Transit auto-unseal, TCP load balancer) instead of one node
#   ENC_APPARMOR_PROFILE=<name>  run every container under that loaded AppArmor profile
# "down" keeps volumes. "destroy" removes them as well (this project's volumes only).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${HERE}"
STATE="${HERE}/.stack-state"

die() { echo "error: $*" >&2; exit 1; }

port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

rand_hex() { openssl rand -hex "$1"; }

cmd_init() {
  umask 027
  "${HERE}/gen-certs.sh"
  if [ ! -f .env ]; then
    ( umask 077
      cp .env.example .env
      local base=19600
      while :; do
        local ok=1 p
        for p in $(seq "${base}" $((base + 23))); do port_free "${p}" || { ok=0; break; }; done
        [ "${ok}" -eq 1 ] && break
        base=$((base + 24))
      done
      sed -i.bak "s/^ENC_PORT_BASE=.*/ENC_PORT_BASE=${base}/; s/^CERT_GID=.*/CERT_GID=$(id -g)/" .env
      rm -f .env.bak
      printf 'HAPROXY_STATS_PASSWORD=%s\n' "$(rand_hex 16)" >>.env
    )
    chmod 600 .env
  fi
  mkdir -p secrets/root secrets/root-replica secrets/ro secrets/dist
  if [ ! -f secrets/root/root-access-key ]; then
    printf 'rfs%s' "$(rand_hex 8)" >secrets/root/root-access-key
    rand_hex 24 | tr -d '\n' >secrets/root/root-secret-key
  fi
  # Replicas get their own random root credential, different from the writer's and given to
  # nobody: clients use the writer's credentials or a read-only IAM user, never a replica's.
  if [ ! -f secrets/root-replica/root-access-key ]; then
    printf 'rep%s' "$(rand_hex 8)" >secrets/root-replica/root-access-key
    rand_hex 24 | tr -d '\n' >secrets/root-replica/root-secret-key
  fi
  chmod 700 secrets
  chmod 750 secrets/root secrets/root-replica secrets/ro secrets/dist
  chmod 640 secrets/root/* secrets/root-replica/*
  echo "init done (.env and secrets/ are gitignored; nothing printed)"
}

load() {
  [ -f .env ] || die "run ./stack.sh init first"
  # Command-line environment wins over .env for the three switches.
  local sch="${ENC_SCHEME:-}" mode="${ENC_TLS_MODE:-}" sse="${ENC_SSE:-}" mint="${ENC_MIN_TLS:-}" ha="${ENC_KMS_HA:-}"
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
  [ -z "${sch}" ] || ENC_SCHEME="${sch}"
  [ -z "${mode}" ] || ENC_TLS_MODE="${mode}"
  [ -z "${sse}" ] || ENC_SSE="${sse}"
  [ -z "${mint}" ] || ENC_MIN_TLS="${mint}"
  [ -z "${ha}" ] || ENC_KMS_HA="${ha}"
  ENC_KMS_HA="${ENC_KMS_HA:-0}"
  export ENC_KMS_HA
  case "${ENC_SCHEME}" in https|http) ;; *) die "ENC_SCHEME must be https or http" ;; esac
  case "${ENC_TLS_MODE}" in classical|hybrid|strict) ;; *) die "ENC_TLS_MODE must be classical, hybrid or strict" ;; esac
  case "${ENC_SSE}" in off|sse-s3|sse-c) ;; *) die "ENC_SSE must be off, sse-s3 or sse-c" ;; esac
  TOPOLOGY="${1:-}"
  if [ -z "${TOPOLOGY}" ] && [ -f "${STATE}" ]; then TOPOLOGY="$(cat "${STATE}")"; fi
  case "${TOPOLOGY}" in
    readonly) SUFFIX=ro; OFF=0 ;;
    distributed) SUFFIX=dist; OFF=12 ;;
    *) die "topology must be readonly or distributed" ;;
  esac
  export COMPOSE_PROJECT_NAME="${ENC_PROJECT_BASE}-${SUFFIX}"
  export ENC_SUFFIX="${SUFFIX}"
  local up_suffix
  up_suffix="$(echo "${SUFFIX}" | tr '[:lower:]' '[:upper:]')"
  eval "ENC_KMS_WRITER_ROLE_ID=\${ENC_KMS_WRITER_ROLE_ID_${up_suffix}:-}"
  eval "ENC_KMS_READER_ROLE_ID=\${ENC_KMS_READER_ROLE_ID_${up_suffix}:-}"
  export ENC_KMS_WRITER_ROLE_ID ENC_KMS_READER_ROLE_ID
  export ENC_EDGE_PORT=$((ENC_PORT_BASE + OFF))
  export ENC_STATS_PORT=$((ENC_PORT_BASE + OFF + 1))
  export ENC_WRITER_PORT=$((ENC_PORT_BASE + OFF + 2))
  export ENC_BAO_PORT=$((ENC_PORT_BASE + OFF + 3))
  if [ "${ENC_SCHEME}" = https ]; then
    export ENC_TLS_PATH=/tls ENC_EDGE_CPORT=8443
  else
    export ENC_TLS_PATH="" ENC_EDGE_CPORT=8080
  fi
  if [ "${ENC_SSE}" = sse-s3 ]; then export ENC_KMS_ENABLE=true; else export ENC_KMS_ENABLE=false; fi
  export ENC_KMS_ADDRESS=https://openbao:8200
  if [ "${ENC_KMS_HA}" = 1 ]; then
    KMS_FILE=docker-compose.openbao-ha.yml; KMS_PROFILE=kmsha; KMS_AA=docker-compose.apparmor.kmsha.yml
  else
    KMS_FILE=docker-compose.openbao.yml; KMS_PROFILE=kms; KMS_AA=docker-compose.apparmor.kms.yml
  fi
  COMPOSE_FILES=(-f "docker-compose.${TOPOLOGY}.yml" -f "${KMS_FILE}")
  # Optional confined AppArmor profile for every container (ENC_APPARMOR_PROFILE=<loaded profile>).
  if [ -n "${ENC_APPARMOR_PROFILE:-}" ]; then
    export ENC_APPARMOR_PROFILE
    COMPOSE_FILES+=(-f "docker-compose.apparmor.${TOPOLOGY}.yml" -f "${KMS_AA}")
  fi
  # The OpenBao services sit in the "kms" (single node) or "kmsha" (three nodes) profile: they
  # only start for ENC_SSE=sse-s3, but stop/down/ps always see them.
  export COMPOSE_PROFILES="${KMS_PROFILE}"
}

dc() { docker compose "${COMPOSE_FILES[@]}" "$@"; }

cmd_up() {
  load "${1:-}"
  echo "${TOPOLOGY}" >"${STATE}"
  if [ "${ENC_SSE}" = sse-s3 ] && [ "${ENC_KMS_HA}" = 1 ]; then
    dc up -d openbao-seal
    "${HERE}/openbao-bootstrap.sh" "${TOPOLOGY}" seal
    dc up -d openbao1
    "${HERE}/openbao-bootstrap.sh" "${TOPOLOGY}" node1
    dc up -d openbao2 openbao3
    "${HERE}/openbao-bootstrap.sh" "${TOPOLOGY}" join
    "${HERE}/openbao-bootstrap.sh" "${TOPOLOGY}" configure
    load "${TOPOLOGY}"
  elif [ "${ENC_SSE}" = sse-s3 ]; then
    dc up -d openbao
    "${HERE}/openbao-bootstrap.sh" "${TOPOLOGY}"
    # Role ids were written to .env by the bootstrap; reload them.
    load "${TOPOLOGY}"
  fi
  if [ "${ENC_SSE}" = sse-s3 ]; then
    dc up -d --wait
  else
    COMPOSE_PROFILES="" dc up -d --wait
  fi
  cmd_reader_user >/dev/null
  echo "stack ${COMPOSE_PROJECT_NAME} is up: scheme=${ENC_SCHEME} tls_mode=${ENC_TLS_MODE} sse=${ENC_SSE}"
}

# Change only the TLS mode: recreates HAProxy and nothing else.
cmd_mode() {
  ENC_TLS_MODE="${2:?classical|hybrid|strict}"
  load "${1:-}"
  COMPOSE_PROFILES="" dc up -d --no-deps haproxy >/dev/null 2>&1
  echo "${COMPOSE_PROJECT_NAME}: HAProxy now runs tls_mode=${ENC_TLS_MODE}"
}

cmd_env() {
  load "${1:-}"
  local host="${ENC_BIND_ADDR}"
  echo "ENC_TOPOLOGY=${TOPOLOGY}"
  echo "ENC_SCHEME=${ENC_SCHEME}"
  echo "ENC_TLS_MODE=${ENC_TLS_MODE}"
  echo "ENC_SSE=${ENC_SSE}"
  echo "ENDPOINT=${ENC_SCHEME}://${host}:${ENC_EDGE_PORT}"
  echo "WRITER_ENDPOINT=${ENC_SCHEME}://${host}:${ENC_WRITER_PORT}"
  echo "ENDPOINT_HOSTNAME_FOR_TLS=localhost"
  if [ "${ENC_SCHEME}" = https ]; then echo "CA_BUNDLE=${HERE}/certs/ca/ca.crt"; fi
  echo "ACCESS_KEY_FILE=${HERE}/secrets/root/root-access-key"
  echo "SECRET_KEY_FILE=${HERE}/secrets/root/root-secret-key"
  case "${ENC_SSE}" in
    sse-s3) echo "S3_SSE_ARGS=(none per request: bucket default encryption AES256 is set by './stack.sh bucket NAME')" ;;
    sse-c) echo "S3_SSE_ARGS=--sse-c AES256 --sse-c-key <32 raw bytes you generate>  (aws s3api put-object/get-object)" ;;
    off) echo "S3_SSE_ARGS=(none)" ;;
  esac
  if [ "${TOPOLOGY}" = readonly ]; then echo "NOTE=writes go to WRITER_ENDPOINT; the proxy answers 405 to anything but GET/HEAD/OPTIONS"; fi
}

cmd_bucket() {
  load ""
  local name="${1:?bucket name}"
  # shellcheck source=/dev/null
  . "${HERE}/../../scripts/pq/lib.sh"
  load_env
  ENC_NET="${COMPOSE_PROJECT_NAME}_default"
  local target="writer"
  [ "${TOPOLOGY}" = readonly ] || target="node0"
  s3 "${target}" s3api create-bucket --bucket "${name}" >/dev/null
  if [ "${ENC_SSE}" = sse-s3 ]; then
    s3 "${target}" s3api put-bucket-encryption --bucket "${name}" \
      --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
    echo "bucket ${name}: default encryption AES256 (SSE-S3 through OpenBao Transit)"
  else
    echo "bucket ${name} created (no default encryption)"
  fi
}

# Create a read-only IAM user on the writer. The IAM store lives on the shared volume, so the
# replicas pick the user up on their next IAM reload (up to about two minutes). Clients that
# only read use this user; the replicas have no credential the clients know.
cmd_reader_user() {
  load ""
  # shellcheck source=/dev/null
  . "${HERE}/../../scripts/pq/lib.sh"
  load_env
  ENC_NET="${COMPOSE_PROJECT_NAME}_default"
  mkdir -p secrets/reader
  if [ ! -f secrets/reader/access-key ]; then
    printf 'rdr%s' "$(rand_hex 8)" >secrets/reader/access-key
    rand_hex 24 | tr -d '\n' >secrets/reader/secret-key
    chmod 750 secrets/reader
    chmod 640 secrets/reader/*
  fi
  local w="writer" ak
  [ "${TOPOLOGY}" = readonly ] || w="node0"
  ak="$(cat secrets/reader/access-key)"
  adminapi "${w}" PUT /rustfs/admin/v3/add-canned-policy?name=pq-readonly --data-binary @- >/dev/null <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::*"]}]}
JSON
  printf '{"secretKey":"%s","status":"enabled"}' "$(cat secrets/reader/secret-key)" \
    | adminapi "${w}" PUT "/rustfs/admin/v3/add-user?accessKey=${ak}" --data-binary @- >/dev/null
  adminapi "${w}" PUT "/rustfs/admin/v3/set-user-or-group-policy?policyName=pq-readonly&userOrGroup=${ak}&isGroup=false" >/dev/null
  echo "read-only user created (credentials in secrets/reader/, nothing printed)"
}

case "${1:-}" in
  reader-user) cmd_reader_user ;;
  init) cmd_init ;;
  up) cmd_up "${2:-}" ;;
  stop) load "${2:-}"; dc stop ;;
  down) load "${2:-}"; dc down ;;
  destroy) load "${2:-}"; dc down -v ;;
  ps) load "${2:-}"; dc ps ;;
  logs) load ""; shift; dc logs --no-color --tail 100 "$@" ;;
  env) cmd_env "${2:-}" ;;
  mode) cmd_mode "${2:-}" "${3:-}" ;;
  bucket) shift; cmd_bucket "$@" ;;
  *) sed -n 2,14p "$0"; exit 2 ;;
esac
