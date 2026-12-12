#!/usr/bin/env bash
# HSM root of trust, as far as it can be tested without hardware: a throwaway OpenBao sealed
# with seal "pkcs11" backed by SoftHSM2 in a container. Shows that
#   - OpenBao initializes with the PKCS#11 seal and unseals itself while the token is present,
#     with no unseal key involved (it has recovery keys instead),
#   - data written before a restart is readable after it,
#   - it cannot unseal when the token is missing or the PIN is wrong,
#   - it unseals again when the token is back, with the data intact.
# SoftHSM2 stores keys in files, so this proves the mechanics of the seal, not hardware
# protection. Own compose project (rustfsha-enc-hsm), no published ports. The project and its
# volumes are removed at the end.
# shellcheck disable=SC2016  # the single-quoted snippets run inside the container
# Needs: docker, network access for the one-time image build (apk add softhsm opensc).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ENC_TOPOLOGY="readonly"
load_env || exit 2
P="${ENC_PROJECT_BASE:-rustfsha-enc}-hsm"
HSM_DIR="${ENC_DIR}/hsm"
PIN_DIR="${ENC_DIR}/secrets/hsm"
mkdir -p "${PIN_DIR}"
chmod 750 "${PIN_DIR}"
if [ ! -s "${PIN_DIR}/pin" ]; then
  ( umask 027; openssl rand -hex 6 | tr -d '\n' >"${PIN_DIR}/pin"; openssl rand -hex 8 | tr -d '\n' >"${PIN_DIR}/so-pin" )
fi

dc() {
  COMPOSE_PROJECT_NAME="${P}" HSM_PIN_DIR="${PIN_DIR}" CERT_GID="${CERT_GID:-0}" OPENBAO_HSM_IMAGE="${OPENBAO_HSM_IMAGE}" \
    docker compose -p "${P}" -f "${HSM_DIR}/docker-compose.hsm.yml" "$@"
}
cleanup() { dc down -v >/dev/null 2>&1 || true; docker rm -f "${P}-variant" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup

status_json() { docker exec "$1" bao status -format=json 2>/dev/null || true; }
jget() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1], ""))' "$1"; }
wait_status() { # wait_status <container> -> prints status json once the API answers
  local out
  for _ in $(seq 1 60); do
    out="$(status_json "$1")"
    [ -n "${out}" ] && { echo "${out}"; return 0; }
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ] || return 1
    sleep 1
  done
  return 1
}
N="${P}-openbao"

info "building the OpenBao + SoftHSM2 test image"
dc build >/dev/null 2>&1 || { fail "image build failed"; summary; exit 1; }

info "creating a SoftHSM2 token and a non-extractable AES-256 key"
dc run --rm --no-deps --user root --entrypoint sh openbao-hsm -c '
  set -e
  mkdir -p /softhsm/tokens
  printf "directories.tokendir = /softhsm/tokens\nobjectstore.backend = file\nlog.level = ERROR\n" >/softhsm/softhsm2.conf
  export SOFTHSM2_CONF=/softhsm/softhsm2.conf
  softhsm2-util --init-token --free --label bao-seal --so-pin "$(cat /run/hsm/so-pin)" --pin "$(cat /run/hsm/pin)" >/dev/null
  pkcs11-tool --module /usr/lib/softhsm/libsofthsm2.so --token-label bao-seal --pin "$(cat /run/hsm/pin)" \
    --keygen --key-type aes:32 --label bao-root-key-aes --sensitive --private >/dev/null
  pkcs11-tool --module /usr/lib/softhsm/libsofthsm2.so --token-label bao-seal --pin "$(cat /run/hsm/pin)" --list-objects --type secrkey
  chown -R 100:1000 /softhsm
' 2>&1 | sed 's/^/      /'
pass "SoftHSM2 token and AES-256 key created (key attributes above)"

dc up -d openbao-hsm >/dev/null 2>&1
out="$(wait_status "${N}")" || { fail "OpenBao did not start with the PKCS#11 seal"; docker logs "${N}" 2>&1 | tail -5; summary; exit 1; }
check_eq "OpenBao reports it is not initialized yet" False "$(jget initialized <<<"${out}")"
( umask 077; docker exec "${N}" bao operator init -recovery-shares=1 -recovery-threshold=1 -format=json >"${PIN_DIR}/init.json" )
out="$(wait_status "${N}")"
check_eq "after init OpenBao is unsealed without any unseal key" False "$(jget sealed <<<"${out}")"
check_eq "seal type" pkcs11 "$(jget type <<<"${out}")"
TOKEN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["root_token"])' "${PIN_DIR}/init.json")"
bao() { docker exec -e "BAO_TOKEN=${TOKEN}" "${N}" bao "$@"; }
bao secrets enable -path=secret -version=2 kv >/dev/null
bao kv put secret/probe value=before-restart >/dev/null
check_eq "secret written" before-restart "$(bao kv get -field=value secret/probe)"

dc restart openbao-hsm >/dev/null 2>&1
out="$(wait_status "${N}")" || out=""
check_eq "after a restart with the token present OpenBao unseals itself" False "$(jget sealed <<<"${out}")"
check_eq "data written before the restart is readable" before-restart "$(bao kv get -field=value secret/probe 2>/dev/null)"

dc stop openbao-hsm >/dev/null 2>&1
variant() { # variant <description> <shell prefix for the server command>
  docker rm -f "${P}-variant" >/dev/null 2>&1
  dc run -d --no-deps --name "${P}-variant" --entrypoint /bin/sh openbao-hsm -c "$2 exec bao server -config=/openbao/config/openbao.hcl" >/dev/null 2>&1
  local out running sealed
  out="$(wait_status "${P}-variant")" || out=""
  sleep 3
  running="$(docker inspect -f '{{.State.Running}}' "${P}-variant" 2>/dev/null)"
  sealed="$(jget sealed <<<"${out}")"
  if [ "${running}" != true ]; then
    pass "$1: OpenBao exits instead of unsealing ($(docker logs "${P}-variant" 2>&1 | grep -iE 'error|fail' | head -1 | cut -c1-160))"
  elif [ "${sealed}" = True ]; then
    pass "$1: OpenBao stays sealed"
  else
    fail "$1: OpenBao is unsealed (sealed='${sealed}')"
  fi
  docker rm -f "${P}-variant" >/dev/null 2>&1
}
printf 'directories.tokendir = /tmp/empty-tokens\nobjectstore.backend = file\n' >"${PIN_DIR}/empty.conf"
variant "token store absent (empty SoftHSM2 token directory)" 'mkdir -p /tmp/empty-tokens; printf "directories.tokendir = /tmp/empty-tokens\nobjectstore.backend = file\n" >/tmp/empty.conf; export SOFTHSM2_CONF=/tmp/empty.conf BAO_HSM_PIN="$(cat /run/hsm/pin)";'
variant "wrong PIN" 'export BAO_HSM_PIN=000000;'
rm -f "${PIN_DIR}/empty.conf"

dc up -d openbao-hsm >/dev/null 2>&1
out="$(wait_status "${N}")" || out=""
check_eq "token back: OpenBao unseals itself again" False "$(jget sealed <<<"${out}")"
check_eq "data intact after the failed attempts" before-restart "$(bao kv get -field=value secret/probe 2>/dev/null)"
summary
