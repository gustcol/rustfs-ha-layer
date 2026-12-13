#!/usr/bin/env bash
# Shared helpers for the external KMS profile tests. Source this file, do not run it.
# shellcheck disable=SC2034  # variables are used by the scripts that source this file
#
# Everything a test creates is named rustfsha-extkms-<name> (compose project, containers,
# networks, volumes) and its state lives under ${EXTKMS_RUNDIR}/extkms-<name>. Secrets are
# generated into mode 600 files in that directory and are never printed or put on a command line.

XK_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
XK_REPO="$(cd "${XK_LIB_DIR}/../../.." && pwd)"
XK_EXT_DIR="${XK_REPO}/deploy/encryption/external-kms"
XK_RUNDIR="${EXTKMS_RUNDIR:-${TMPDIR:-/tmp}/extkms-run}"

# Image pins. Override with a local tag when the registry is not reachable.
RUSTFS_IMAGE="${RUSTFS_IMAGE:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}"
OPENBAO_IMAGE="${OPENBAO_IMAGE:-openbao/openbao:2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9}"
MOTO_IMAGE="${MOTO_IMAGE:-motoserver/moto@sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219}"
LOWKEY_IMAGE="${LOWKEY_IMAGE:-nagyesta/lowkey-vault:7.3.37-ubi10-minimal}"
AWSCLI_IMAGE="${AWSCLI_IMAGE:-amazon/aws-cli:2.34.0@sha256:97cc5f847898f54432492c128408c62e0df2153d9ad36573be8e5a03826123b0}"
TOOLS_IMAGE="${TOOLS_IMAGE:-nicolaka/netshoot@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a}"
# uid:gid the images run as (needed to hand secret files to the container user).
RUSTFS_UIDGID="${RUSTFS_UIDGID:-10001:10001}"
OPENBAO_UIDGID="${OPENBAO_UIDGID:-100:1000}"

XK_PASS=0
XK_FAIL=0
pass() { echo "PASS: $*"; XK_PASS=$((XK_PASS + 1)); }
fail() { echo "FAIL: $*"; XK_FAIL=$((XK_FAIL + 1)); }
info() { echo "      $*"; }
note() { echo "NOTE: $*"; }

# check_eq <description> <expected> <actual>
check_eq() {
  if [ "$2" = "$3" ]; then pass "$1 (got: $3)"; else fail "$1 (expected: $2, got: $3)"; fi
}
# check_ok <description> <command...>: PASS when the command exits 0.
check_ok() {
  local d="$1"
  shift
  if "$@" >/dev/null 2>&1; then pass "${d}"; else fail "${d}"; fi
}
# check_fails <description> <command...>: PASS when the command exits non-zero.
check_fails() {
  local d="$1"
  shift
  if "$@" >/dev/null 2>&1; then fail "${d}"; else pass "${d}"; fi
}
summary() {
  echo "----"
  echo "passed: ${XK_PASS}  failed: ${XK_FAIL}"
  [ "${XK_FAIL}" -eq 0 ]
}

xk_rand_hex() { openssl rand -hex "$1"; }
sha256_of() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }
now_s() { date +%s; }

# xk_secret_file <path> <value>: write a value to a mode 600 file without a trailing newline.
xk_secret_file() {
  ( umask 077; printf '%s' "$2" >"$1" )
  chmod 600 "$1"
}

# xk_grant <uid:gid> <path...>: give a container user read access to files that were created
# mode 600. As root this is a chown; otherwise group/other read is the only option and a
# warning says so.
xk_grant() {
  local ug="$1"
  shift
  if [ "$(id -u)" = 0 ]; then
    chown -R "${ug}" "$@"
  else
    chmod -R go+rX "$@"
    note "not root: secret files are readable by other local users until cleanup" >&2
  fi
}

xk_port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
# xk_pick_subnet <name>: a /24 in 10.247.0.0/16 that no existing Docker network uses. The host
# this was written for had used up Docker's default address pools, so compose networks get an
# explicit subnet.
xk_pick_subnet() {
  local n used ids
  n=$(( $(printf '%s' "$1" | cksum | cut -d' ' -f1) % 200 + 20 ))
  mapfile -t ids < <(docker network ls -q)
  used="$(docker network inspect "${ids[@]}" --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null)"
  while grep -q "10.247.${n}.0/24" <<<"${used}"; do n=$((n + 1)); done
  echo "10.247.${n}.0/24"
}
xk_free_port() {
  local p="${1:-19800}"
  while ! xk_port_free "${p}"; do p=$((p + 1)); done
  echo "${p}"
}

# xk_env_set <key> <value>: set a value in compose.env.
xk_env_set() {
  local f="${XK_STATE}/compose.env" tmp
  tmp="$(mktemp)"
  grep -v "^$1=" "${f}" >"${tmp}" 2>/dev/null || true
  printf '%s=%s\n' "$1" "$2" >>"${tmp}"
  cat "${tmp}" >"${f}"
  rm -f "${tmp}"
}

# xk_init <name> [key-name]: define project, state directory, ports and the compose env file.
xk_init() {
  XK_NAME="$1"
  XK_KMS_KEY="${2:-rustfs-sse}"
  XK_PROJECT="rustfsha-extkms-${XK_NAME}"
  XK_STATE="${XK_RUNDIR}/extkms-${XK_NAME}"
  XK_NET="${XK_PROJECT}_default"
  XK_FILES=()
  ( umask 077
    mkdir -p "${XK_STATE}/secrets/root" "${XK_STATE}/secrets/kms" "${XK_STATE}/certs" "${XK_STATE}/seal" "${XK_STATE}/work" )
  chmod 700 "${XK_STATE}" "${XK_STATE}/secrets"
  if [ ! -s "${XK_STATE}/secrets/root/access-key" ]; then
    xk_secret_file "${XK_STATE}/secrets/root/access-key" "rfs$(xk_rand_hex 8)"
    xk_secret_file "${XK_STATE}/secrets/root/secret-key" "$(xk_rand_hex 24)"
  fi
  xk_grant "${RUSTFS_UIDGID}" "${XK_STATE}/secrets/root"
  if [ ! -s "${XK_STATE}/compose.env" ]; then
    ( umask 077
      {
        echo "COMPOSE_PROJECT_NAME=${XK_PROJECT}"
        echo "XK_EXT_DIR=${XK_EXT_DIR}"
        echo "XK_STATE=${XK_STATE}"
        echo "XK_KMS_KEY=${XK_KMS_KEY}"
        echo "XK_SUBNET=$(xk_pick_subnet "${XK_NAME}")"
        echo "XK_BAO_PORT=$(xk_free_port $((19800 + $(printf '%s' "${XK_NAME}" | cksum | cut -d' ' -f1) % 40 * 10)))"
        echo "XK_S3_PORT=$(xk_free_port $((19900 + $(printf '%s' "${XK_NAME}" | cksum | cut -d' ' -f1) % 40 * 10)))"
        echo "RUSTFS_IMAGE=${RUSTFS_IMAGE}"
        echo "OPENBAO_IMAGE=${OPENBAO_IMAGE}"
        echo "MOTO_IMAGE=${MOTO_IMAGE}"
        echo "LOWKEY_IMAGE=${LOWKEY_IMAGE}"
        echo "XK_APPARMOR_PROFILE=${XK_APPARMOR_PROFILE:-rustfs-hardening-default}"
      } >"${XK_STATE}/compose.env" )
  fi
  export COMPOSE_PROJECT_NAME="${XK_PROJECT}"
}

# xk_dc <compose args...>: docker compose for this test, with the files in XK_FILES.
xk_dc() {
  local args=() f
  for f in "${XK_FILES[@]}"; do args+=(-f "${f}"); done
  docker compose -p "${XK_PROJECT}" --env-file "${XK_STATE}/compose.env" "${args[@]}" "$@"
}

# xk_cleanup: remove this test's containers, volumes and network, and its state directory.
# Only objects carrying the project prefix are touched. EXTKMS_KEEP=1 keeps everything.
xk_cleanup() {
  [ "${EXTKMS_KEEP:-0}" = 1 ] && { note "EXTKMS_KEEP=1, leaving ${XK_PROJECT} in place"; return 0; }
  if [ "${#XK_FILES[@]}" -gt 0 ]; then
    XK_ALL_PROFILES=1 COMPOSE_PROFILES='*' xk_dc down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  local c
  for c in $(docker ps -a --filter "name=^${XK_PROJECT}-" --format '{{.Names}}'); do docker rm -f "${c}" >/dev/null 2>&1 || true; done
  for c in $(docker volume ls -q --filter "name=^${XK_PROJECT}_"); do docker volume rm "${c}" >/dev/null 2>&1 || true; done
  docker network rm "${XK_NET}" >/dev/null 2>&1 || true
  rm -rf "${XK_STATE}"
}

# xk_wait <seconds> <command...>: poll a command once a second until it succeeds.
xk_wait() {
  local n="$1" i
  shift
  for ((i = 0; i < n; i++)); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  return 1
}

# xk_net_cut <container> / xk_net_restore <container> <alias...>: take a container off the
# project network and put it back with the same address and DNS names. Used to make an emulator
# unreachable without losing the state it holds in memory (a stop would, for moto). The address
# may change; peers that cache an address must resolve names again (see the HAProxy resolvers).
xk_net_cut() { docker network disconnect "${XK_NET}" "$1"; }
xk_net_restore() {
  local c="$1" a=() x
  shift
  for x in "$@"; do a+=(--alias "${x}"); done
  docker network connect "${a[@]}" "${XK_NET}" "${c}"
}

# ---- certificates ------------------------------------------------------------------------

# xk_gen_ca <dir>: self-signed test CA (ca.crt, ca.key), ECDSA P-256, 30 days.
xk_gen_ca() {
  local d="$1"
  ( umask 077
    mkdir -p "${d}"
    openssl ecparam -name prime256v1 -genkey -noout -out "${d}/ca.key" 2>/dev/null
    openssl req -new -x509 -key "${d}/ca.key" -sha256 -days 30 -subj "/CN=extkms-test-ca" -out "${d}/ca.crt" )
  chmod 644 "${d}/ca.crt"
}

# xk_gen_server <ca-dir> <out-dir> <cn> <san,...>: server certificate (tls.crt, tls.key, ca.crt)
# signed by the CA. SAN entries look like DNS:openbao,IP:127.0.0.1.
xk_gen_server() {
  local ca="$1" out="$2" cn="$3" san="$4" ext
  ext="$(mktemp)"
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "${san}" >"${ext}"
  ( umask 077
    mkdir -p "${out}"
    # XK_RSA=1 for peers whose TLS stack cannot use an ECDSA certificate (the Java based emulator).
    if [ "${XK_RSA:-0}" = 1 ]; then openssl genrsa -out "${out}/tls.key" 2048 2>/dev/null
    else openssl ecparam -name prime256v1 -genkey -noout -out "${out}/tls.key" 2>/dev/null; fi
    openssl req -new -key "${out}/tls.key" -subj "/CN=${cn}" -out "${out}/tls.csr"
    openssl x509 -req -in "${out}/tls.csr" -CA "${ca}/ca.crt" -CAkey "${ca}/ca.key" -CAcreateserial \
      -sha256 -days 30 -extfile "${ext}" -out "${out}/tls.crt" 2>/dev/null )
  rm -f "${ext}" "${out}/tls.csr"
  cp "${ca}/ca.crt" "${out}/ca.crt"
  chmod 644 "${out}/tls.crt" "${out}/ca.crt"
  chmod 600 "${out}/tls.key"
}

# ---- OpenBao -----------------------------------------------------------------------------

# xk_bao <bao args...>: run the bao CLI inside the project's OpenBao container. BAO_TOKEN is
# taken from this shell's environment (passed by name, never as an argument).
xk_bao() { docker exec -i -e BAO_TOKEN -e BAO_NAMESPACE "${XK_PROJECT}-openbao" bao "$@"; }
xk_bao_status() { docker exec "${XK_PROJECT}-openbao" bao status -format=json 2>/dev/null; }
# xk_jget <key>: read one top-level key from JSON on stdin.
xk_jget() {
  python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(d.get(sys.argv[1], ""))
except ValueError:
    print("")
' "$1"
}
xk_bao_field() { xk_bao_status | xk_jget "$1"; }
xk_bao_api_up() { [ -n "$(xk_bao_status)" ]; }
xk_bao_unsealed() { [ "$(xk_bao_field sealed)" = "False" ]; }
xk_bao_sealed() { [ "$(xk_bao_field sealed)" = "True" ]; }
xk_bao_logs() { docker logs "${XK_PROJECT}-openbao" 2>&1; }

# xk_bao_init_auto: initialize an auto-unseal OpenBao (recovery keys). Output stays in a 600 file.
xk_bao_init_auto() {
  local f="${XK_STATE}/secrets/openbao-init.json"
  ( umask 077; docker exec "${XK_PROJECT}-openbao" bao operator init -recovery-shares=1 -recovery-threshold=1 -format=json >"${f}" )
  [ -s "${f}" ]
}
xk_bao_root_token() { xk_jget root_token <"${XK_STATE}/secrets/openbao-init.json"; }

# xk_bao_configure_transit <policy-file> [token_ttl] [token_max_ttl]: Transit engine and key, KV v2
# for RustFS key metadata, policy, AppRole. Writes role id to compose.env and secret id to a file.
xk_bao_configure_transit() {
  local policy="$1" ttl="${2:-1h}" maxttl="${3:-0}"
  BAO_TOKEN="$(xk_bao_root_token)"
  export BAO_TOKEN
  xk_bao secrets enable transit >/dev/null
  xk_bao secrets enable -path=secret -version=2 kv >/dev/null
  xk_bao write -f "transit/keys/${XK_KMS_KEY}" type=aes256-gcm96 >/dev/null
  sed "s/@KEY@/${XK_KMS_KEY}/g" "${policy}" | xk_bao policy write rustfs - >/dev/null
  xk_bao auth enable approle >/dev/null
  xk_bao write auth/approle/role/rustfs token_policies=rustfs "token_ttl=${ttl}" "token_max_ttl=${maxttl}" \
    secret_id_ttl=0 token_num_uses=0 >/dev/null
  xk_env_set XK_ROLE_ID "$(xk_bao read -field=role_id auth/approle/role/rustfs/role-id)"
  xk_secret_file "${XK_STATE}/secrets/kms/secret-id" "$(xk_bao write -f -field=secret_id auth/approle/role/rustfs/secret-id)"
  cp "${XK_STATE}/certs/openbao/ca.crt" "${XK_STATE}/secrets/kms/ca.crt"
  chmod 644 "${XK_STATE}/secrets/kms/ca.crt"
  xk_grant "${RUSTFS_UIDGID}" "${XK_STATE}/secrets/kms"
  # The audit device (stdout) is declared in common/openbao.hcl; OpenBao 2.6 refuses to enable
  # devices over the API.
}

# xk_audit_count <path-fragment>: how many audit request lines in the OpenBao log mention it.
xk_audit_count() { xk_bao_logs | grep '"type":"request"' | grep -c "$1" || true; }

# ---- RustFS and S3 ------------------------------------------------------------------------

xk_rustfs_ready() { docker exec "${XK_PROJECT}-rustfs" curl -fsS http://localhost:9000/health/ready; }
xk_rustfs_logs() { docker logs "${XK_PROJECT}-rustfs" 2>&1; }

# xk_s3 <aws args...>: AWS CLI against the project's RustFS with the root credentials read from
# the secret files inside the client container. Files in ${XK_STATE}/work appear as /work.
xk_s3() {
  docker run --rm --network "${XK_NET}" -v "${XK_STATE}/secrets/root:/run/secrets:ro" \
    -v "${XK_STATE}/work:/work" -w /work -e AWS_EC2_METADATA_DISABLED=true -e AWS_DEFAULT_REGION=us-east-1 \
    --entrypoint sh "${AWSCLI_IMAGE}" -c \
    'AWS_ACCESS_KEY_ID="$(cat /run/secrets/access-key)" AWS_SECRET_ACCESS_KEY="$(cat /run/secrets/secret-key)" exec aws --endpoint-url http://rustfs:9000 "$@"' \
    sh "$@"
}

# xk_bucket <name> [enc]: create a bucket; with "enc" turn on default SSE-S3 (AES256).
xk_bucket() {
  xk_s3 s3api create-bucket --bucket "$1" >/dev/null || return 1
  if [ "${2:-}" = enc ]; then
    xk_s3 s3api put-bucket-encryption --bucket "$1" \
      --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null
  fi
}
xk_put() { xk_s3 s3api put-object --bucket "$1" --key "$2" --body "/work/$3" >/dev/null; }
xk_get() { xk_s3 s3api get-object --bucket "$1" --key "$2" "/work/$3" >/dev/null; }

# xk_make_object <file> <marker>: random 256 KiB with a known text marker at the start.
xk_make_object() {
  { printf '%s\n' "$2"; head -c 262144 /dev/urandom; } >"${XK_STATE}/work/$1"
}

# xk_marker_in_volume <marker>: number of files in the RustFS data volume that contain the marker.
xk_marker_in_volume() {
  docker run --rm -v "${XK_PROJECT}_rustfs-data:/data:ro" --entrypoint sh "${TOOLS_IMAGE}" -c \
    'grep -rlF -- "$1" /data 2>/dev/null | wc -l' sh "$1" | tr -d ' \n'
}

# xk_roundtrip <description> <bucket> <key>: PUT then GET a fresh object and compare checksums.
xk_roundtrip() {
  local d="$1" b="$2" k="$3" f="rt-${3}.bin" back="rt-${3}.back"
  xk_make_object "${f}" "extkms-marker-${k}"
  if ! xk_put "${b}" "${k}" "${f}"; then fail "${d}: PUT failed"; return 1; fi
  rm -f "${XK_STATE}/work/${back}"
  xk_get "${b}" "${k}" "${back}" || { fail "${d}: GET failed"; return 1; }
  check_eq "${d}" "$(sha256_of "${XK_STATE}/work/${f}")" "$(sha256_of "${XK_STATE}/work/${back}" 2>/dev/null)"
}

# xk_get_ok <bucket> <key> <file>: succeeds when a GET returns the same bytes that were put.
xk_get_ok() {
  local back="chk-$2.back"
  rm -f "${XK_STATE}/work/${back}"
  xk_get "$1" "$2" "${back}" 2>/dev/null || return 1
  [ "$(sha256_of "${XK_STATE}/work/${back}" 2>/dev/null)" = "$(sha256_of "${XK_STATE}/work/$3")" ]
}

xk_require_docker() {
  command -v docker >/dev/null || { echo "docker not found" >&2; return 1; }
  command -v openssl >/dev/null || { echo "openssl not found" >&2; return 1; }
  command -v python3 >/dev/null || { echo "python3 not found" >&2; return 1; }
}
