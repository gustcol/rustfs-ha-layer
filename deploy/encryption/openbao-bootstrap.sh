#!/usr/bin/env bash
# Initialize, unseal and configure the throwaway OpenBao used by the encrypted stacks:
# Transit engine and key, KV v2 for RustFS key metadata, least-privilege policies, AppRole
# identities for writer and reader nodes. Idempotent. Test setup: the single unseal key and the
# root token are written to secrets/openbao-init.json (mode 600). For anything real use
# auto-unseal (see hsm/ and docs/ENCRYPTION.md) and do not keep a root token around.
#
# Secrets go to secrets/<ro|dist>/kms-<role>/secret-id, role ids to .env as ENC_KMS_<ROLE>_ROLE_ID_<RO|DIST>.
# Usage: openbao-bootstrap.sh readonly|distributed
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${HERE}"
ha_override="${ENC_KMS_HA:-}"
# shellcheck disable=SC1091
. ./.env
[ -z "${ha_override}" ] || ENC_KMS_HA="${ha_override}"
case "${1:?topology}" in readonly) SUF=ro ;; distributed) SUF=dist ;; *) echo "bad topology" >&2; exit 2 ;; esac
PHASE="${2:-single}"
CNAME="${ENC_PROJECT_BASE}-${SUF}-openbao"
KEY="${ENC_KMS_KEY:-rustfs-sse}"
INIT="${HERE}/secrets/openbao-init-${SUF}.json"
umask 027
bao() { docker exec -i -e BAO_TOKEN "${CNAME}" bao "$@"; }
status_json() { docker exec "${CNAME}" bao status -format=json 2>/dev/null || true; }
jget() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1], ""))' "$1"; }
wait_api() {
  out=""
  for _ in $(seq 1 90); do
    out="$(status_json)"
    [ -n "${out}" ] && return 0
    sleep 1
  done
  echo "OpenBao ${CNAME} did not answer" >&2
  return 1
}
# Wait until ${CNAME} is the active node (sys/leader reports is_self). Right after an unseal a raft
# node is unsealed but not yet active, and writes then fail with "local node not active but active
# cluster node not found".
wait_active() {
  for _ in $(seq 1 60); do
    if docker exec "${CNAME}" bao read -format=json sys/leader 2>/dev/null \
      | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["data"].get("is_self") else 1)' 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  echo "OpenBao ${CNAME} did not become the active node" >&2
  return 1
}
root_token() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["root_token"])' "$1"; }
# Initialize once. The decision comes from the reported state: only an explicit "False" starts
# an init, "True" never does, and anything else (an answer that is not parsable yet) is retried.
# If init still reports "already initialized" (a race with another run), that counts as done as
# long as the init file from the first run exists.
ensure_init() { # ensure_init <init args...>
  local state=""
  for _ in $(seq 1 30); do
    state="$(status_json | jget initialized)"
    [ -n "${state}" ] && break
    sleep 1
  done
  if [ "${state}" = "False" ]; then
    local tmp
    tmp="$(mktemp)"
    if ( umask 077; docker exec "${CNAME}" bao operator init "$@" -format=json >"${tmp}" 2>"${tmp}.err" ); then
      ( umask 077; cat "${tmp}" >"${INIT}" )
      echo "OpenBao initialized (secrets/$(basename "${INIT}"))"
    elif grep -qi "already initialized" "${tmp}.err" && [ -s "${INIT}" ]; then
      echo "OpenBao was initialized by an earlier run; keeping ${INIT}"
    else
      cat "${tmp}.err" >&2; rm -f "${tmp}" "${tmp}.err"; return 1
    fi
    rm -f "${tmp}" "${tmp}.err"
  elif [ "${state}" = "True" ] && [ ! -s "${INIT}" ]; then
    echo "OpenBao is initialized but ${INIT} is missing: nothing to unseal or log in with" >&2
    return 1
  fi
}

phase_single() {
  wait_api
  ensure_init -key-shares=1 -key-threshold=1 || return 1
  unseal_if_sealed || return 1
  wait_active
}

# Shamir seal: unseal from the stored init file (test setup only; the key sits in a mode-600 file).
# With an auto-unseal seal OpenBao unseals itself and is never sealed here.
unseal_if_sealed() {
  out="$(status_json)"
  [ "$(echo "${out}" | jget sealed)" = "True" ] || return 0
  if [ ! -s "${INIT}" ]; then
    echo "OpenBao ${CNAME} is sealed and ${INIT} is missing. Unseal it by hand with each key holder running:" >&2
    echo "  docker exec -it ${CNAME} bao operator unseal" >&2
    return 1
  fi
  unseal_key="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["unseal_keys_b64"][0])' "${INIT}")"
  printf '%s' "${unseal_key}" | docker exec -i "${CNAME}" bao write sys/unseal key=- >/dev/null
  echo "OpenBao ${CNAME} unsealed"
}

# Unseal after a restart or a recreate (stack.sh unseal). Single node: the Shamir key from the init
# file. HA profile: the seal instance is the only Shamir instance; the KMS nodes then unseal themselves.
phase_unseal() {
  if [ "${ENC_KMS_HA:-0}" = 1 ]; then
    CNAME="${ENC_PROJECT_BASE}-${SUF}-openbao-seal"
    INIT="${HERE}/secrets/openbao-seal-init-${SUF}.json"
  fi
  wait_api
  unseal_if_sealed || return 1
  wait_active || return 1
  if [ "${ENC_KMS_HA:-0}" = 1 ]; then
    local n s
    for n in 1 2 3; do
      for _ in $(seq 1 60); do
        s="$(docker exec "${ENC_PROJECT_BASE}-${SUF}-openbao${n}" bao status -format=json 2>/dev/null | jget sealed 2>/dev/null || true)"
        [ "${s}" = False ] && break
        sleep 1
      done
      echo "KMS node openbao${n}: sealed=${s:-unknown}"
    done
  fi
}

# HA profile, step 1: the separate OpenBao that holds the auto-unseal Transit key.
phase_seal() {
  CNAME="${ENC_PROJECT_BASE}-${SUF}-openbao-seal"
  INIT="${HERE}/secrets/openbao-seal-init-${SUF}.json"
  phase_single
  export BAO_TOKEN
  BAO_TOKEN="$(root_token "${INIT}")"
  if ! bao secrets list -format=json | python3 -c 'import json,sys; sys.exit(0 if "transit/" in json.load(sys.stdin) else 1)'; then
    bao secrets enable transit >/dev/null
  fi
  bao read transit/keys/autounseal >/dev/null 2>&1 || bao write -f transit/keys/autounseal type=aes256-gcm96 >/dev/null
  printf 'path "transit/encrypt/autounseal" {\n  capabilities = ["update"]\n}\npath "transit/decrypt/autounseal" {\n  capabilities = ["update"]\n}\n' | bao policy write autounseal - >/dev/null
  mkdir -p "secrets/${SUF}/seal"
  # A token from an earlier seal instance (its volume was removed) is useless and makes the nodes
  # fail with 403 on transit/encrypt/autounseal; check it against this instance and reissue it.
  if [ -s "secrets/${SUF}/seal/token" ] && ! (BAO_TOKEN="$(cat "secrets/${SUF}/seal/token")"; export BAO_TOKEN; bao token lookup >/dev/null 2>&1); then
    echo "stored seal token is not valid on this seal instance; issuing a new one"
    rm -f "secrets/${SUF}/seal/token"
  fi
  if [ ! -s "secrets/${SUF}/seal/token" ]; then
    # Periodic, orphan token: the node renews it by itself (disable_renewal is false).
    bao token create -orphan -policy=autounseal -period=768h -field=token | tr -d '\n' >"secrets/${SUF}/seal/token"
  fi
  chmod 750 "secrets/${SUF}/seal"; chmod 640 "secrets/${SUF}/seal/token"
  echo "seal instance ready: Transit key autounseal, policy autounseal, node token"
}

# HA profile, step 2: initialize the first KMS node. The other nodes join through retry_join and
# unseal themselves with the seal instance; no unseal key exists for them (recovery keys only).
phase_node1() {
  CNAME="${ENC_PROJECT_BASE}-${SUF}-openbao1"
  wait_api
  ensure_init -recovery-shares=1 -recovery-threshold=1 || return 1
  for _ in $(seq 1 60); do
    [ "$(status_json | jget sealed)" = "False" ] && return 0
    sleep 1
  done
  echo "KMS node 1 did not unseal" >&2
  return 1
}

# HA profile, step 3: wait until the raft cluster has three voting members.
phase_join() {
  CNAME="${ENC_PROJECT_BASE}-${SUF}-openbao1"
  export BAO_TOKEN
  BAO_TOKEN="$(root_token "${INIT}")"
  for _ in $(seq 1 90); do
    n="$(bao operator raft list-peers -format=json 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]["config"]["servers"]))' 2>/dev/null || echo 0)"
    [ "${n}" = 3 ] && { echo "raft cluster has 3 members"; return 0; }
    sleep 2
  done
  echo "raft cluster did not reach 3 members" >&2
  return 1
}

# HA profile: the container of the node that currently is the raft leader (waits for an election).
find_active() {
  local n
  for _ in $(seq 1 90); do
    for n in 1 2 3; do
      if docker exec "${ENC_PROJECT_BASE}-${SUF}-openbao${n}" bao read -format=json sys/leader 2>/dev/null \
        | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["data"].get("is_self") else 1)' 2>/dev/null; then
        echo "${ENC_PROJECT_BASE}-${SUF}-openbao${n}"
        return 0
      fi
    done
    sleep 1
  done
  return 1
}

phase_configure() {
  export BAO_TOKEN
  BAO_TOKEN="$(root_token "${INIT}")"
  if [ "${ENC_KMS_HA:-0}" = 1 ]; then
    CNAME="$(find_active)" || { echo "no active KMS node" >&2; return 1; }
  fi
  wait_api
  wait_active || return 1

  have_mount() { bao secrets list -format=json | python3 -c 'import json,sys; sys.exit(0 if sys.argv[1] in json.load(sys.stdin) else 1)' "$1"; }
  have_auth() { bao auth list -format=json | python3 -c 'import json,sys; sys.exit(0 if sys.argv[1] in json.load(sys.stdin) else 1)' "$1"; }

  have_mount transit/ || bao secrets enable transit >/dev/null
  have_mount secret/ || bao secrets enable -path=secret -version=2 kv >/dev/null
  have_auth approle/ || bao auth enable approle >/dev/null
  if ! bao read "transit/keys/${KEY}" >/dev/null 2>&1; then
    # AES-256-GCM key, not exportable (the default), deletion not allowed (the default).
    bao write -f "transit/keys/${KEY}" type=aes256-gcm96 >/dev/null
    echo "Transit key ${KEY} created (aes256-gcm96)"
  fi

  for role in writer reader; do
    sed "s/@KEY@/${KEY}/g" "openbao/policies/rustfs-${role}.hcl" | bao policy write "rustfs-${role}" - >/dev/null
    bao write "auth/approle/role/rustfs-${role}" token_policies="rustfs-${role}" \
      token_ttl=1h token_max_ttl=24h secret_id_ttl=0 >/dev/null
    dest="secrets/${SUF}/kms-${role}"
    mkdir -p "${dest}"
    # A stored secret id from another OpenBao instance (for example the HA profile, which shares this
    # path, or a volume that was destroyed) is useless; check it against this instance (read from
    # stdin, never on a command line) and issue a new one if it is unknown here.
    if [ -s "${dest}/secret-id" ] && ! grep -q '"secret_id_accessor"' <<<"$(bao write -format=json "auth/approle/role/rustfs-${role}/secret-id/lookup" secret_id=- <"${dest}/secret-id" 2>/dev/null || true)"; then
      echo "stored ${role} secret id is not valid on this OpenBao; issuing a new one"
      rm -f "${dest}/secret-id"
    fi
    if [ ! -s "${dest}/secret-id" ]; then
      bao write -f -field=secret_id "auth/approle/role/rustfs-${role}/secret-id" | tr -d '\n' >"${dest}/secret-id"
      chmod 640 "${dest}/secret-id"
    fi
    rid="$(bao read -field=role_id "auth/approle/role/rustfs-${role}/role-id")"
    # Nodes that kept retrying with an invalid secret id lock the role out (OpenBao user lockout on
    # AppRole), and the lockout also rejects the correct secret id until it expires. The unlock is
    # idempotent, so clear it on every configure run.
    acc="$(bao auth list -format=json | python3 -c 'import json,sys; print(json.load(sys.stdin)["approle/"]["accessor"])')"
    bao write -f "sys/locked-users/${acc}/unlock/${rid}" >/dev/null
    var="ENC_KMS_$(echo "${role}" | tr "[:lower:]" "[:upper:]")_ROLE_ID_$(echo "${SUF}" | tr "[:lower:]" "[:upper:]")"
    if ! grep -qx "${var}=${rid}" .env; then
      grep -v "^${var}=" .env >.env.new || true
      printf '%s=%s\n' "${var}" "${rid}" >>.env.new
      chmod 600 .env.new && mv .env.new .env
    fi
  done
  echo "OpenBao ready: transit key ${KEY}, policies rustfs-writer and rustfs-reader, AppRole identities"
}

case "${PHASE}" in
  single) phase_single; phase_configure ;;
  seal) phase_seal ;;
  node1) phase_node1 ;;
  join) phase_join ;;
  configure) phase_configure ;;
  unseal) phase_unseal ;;
  *) echo "unknown phase ${PHASE}" >&2; exit 2 ;;
esac
