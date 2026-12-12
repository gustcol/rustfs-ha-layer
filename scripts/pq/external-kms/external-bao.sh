#!/usr/bin/env bash
# Profile external-bao: RustFS 1.0.7 uses a Transit mount on an OpenBao or Vault server that
# the operator already runs, outside the RustFS stack. The "existing" server is a second,
# separate compose project on a shared network. Covers TLS with CA verification, a least
# privilege policy proven by denied operations, AppRole renewal, token expiry with a token
# file, server outage and restart, wrong CA and wrong host name, and a namespace.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
xk_require_docker || exit 2
EXTNET="rustfsha-extkms-extnet"
SRV=extbao-srv
APP=extbao-app
KEY=rustfs-sse
APPROLE_FILES_EXTRA="${XK_EXT_DIR}/external-bao/docker-compose.client-approle.yml"
TOKENFILE_FILES_EXTRA="${XK_EXT_DIR}/external-bao/docker-compose.client-tokenfile.yml"

use_srv() { xk_init "${SRV}" "${KEY}"; XK_FILES=("${XK_EXT_DIR}/external-bao/docker-compose.server.yml"); xk_env_set XK_EXTNET "${EXTNET}"; }
use_app() { # <approle|tokenfile>
  xk_init "${APP}" "${KEY}"
  xk_env_set XK_EXTNET "${EXTNET}"
  case "${1:-approle}" in
    approle) XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${APPROLE_FILES_EXTRA}") ;;
    tokenfile) XK_FILES=("${XK_EXT_DIR}/common/docker-compose.rustfs.yml" "${TOKENFILE_FILES_EXTRA}") ;;
  esac
}
cleanup() {
  use_app approle; xk_cleanup
  use_srv; xk_cleanup
  docker network rm "${EXTNET}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

srv_unseal() {
  local k
  k="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["unseal_keys_b64"][0])' "${XK_STATE}/secrets/openbao-init.json")"
  printf '%s' "${k}" | xk_bao write sys/unseal key=- >/dev/null
}
srv_ctx() { use_srv; BAO_TOKEN="$(xk_bao_root_token)"; export BAO_TOKEN; }
srv_audit() { use_srv; xk_audit_count "$1"; }
app_rustfs_up() { xk_dc up -d rustfs >/dev/null; xk_wait 120 xk_rustfs_ready; }
app_ctx() { use_app "${1:-approle}"; }

# kms_setup <namespace|"">: Transit, KV v2, policy, AppRole in the given namespace (or the root
# namespace). Writes role id to the app compose.env and the secret id to the app secret dir.
kms_setup() {
  local ns="$1" ttl="${2:-90s}" maxttl="${3:-180s}" role_id sec
  srv_ctx
  if [ -n "${ns}" ]; then BAO_NAMESPACE="${ns}"; export BAO_NAMESPACE; else unset BAO_NAMESPACE; fi
  xk_bao secrets enable transit >/dev/null || return 1
  xk_bao secrets enable -path=secret -version=2 kv >/dev/null || return 1
  xk_bao write -f "transit/keys/${KEY}" type=aes256-gcm96 >/dev/null || return 1
  sed "s/@KEY@/${KEY}/g" "${XK_EXT_DIR}/external-bao/rustfs-policy.hcl" | xk_bao policy write rustfs - >/dev/null || return 1
  xk_bao auth enable approle >/dev/null || return 1
  xk_bao write auth/approle/role/rustfs token_policies=rustfs "token_ttl=${ttl}" "token_max_ttl=${maxttl}" secret_id_ttl=0 >/dev/null || return 1
  role_id="$(xk_bao read -field=role_id auth/approle/role/rustfs/role-id)"
  sec="$(xk_bao write -f -field=secret_id auth/approle/role/rustfs/secret-id)"
  local ca="${XK_STATE}/certs/openbao/ca.crt"
  use_app approle
  xk_env_set XK_ROLE_ID "${role_id}"
  xk_secret_file "${XK_STATE}/secrets/kms/secret-id" "${sec}"
  cp "${ca}" "${XK_STATE}/secrets/kms/ca.crt"
  chmod 644 "${XK_STATE}/secrets/kms/ca.crt"
  xk_grant "${RUSTFS_UIDGID}" "${XK_STATE}/secrets/kms"
  unset BAO_NAMESPACE
}

echo "== setup: the existing server (separate compose project, own CA, Shamir seal)"
docker network create --subnet "$(xk_pick_subnet extnet)" "${EXTNET}" >/dev/null
use_srv
xk_gen_ca "${XK_STATE}/certs/ca"
xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/openbao" vault "DNS:vault.external.test,DNS:localhost,IP:127.0.0.1"
xk_grant "${OPENBAO_UIDGID}" "${XK_STATE}/certs/openbao"
xk_dc up -d openbao >/dev/null
xk_wait 60 xk_bao_api_up || { fail "server did not start"; summary; exit 1; }
( umask 077; docker exec "${XK_PROJECT}-openbao" bao operator init -key-shares=1 -key-threshold=1 -format=json >"${XK_STATE}/secrets/openbao-init.json" )
srv_unseal
if xk_wait 30 xk_bao_unsealed; then pass "external server initialized and unsealed with a Shamir key"; else fail "server not unsealed"; summary; exit 1; fi
kms_setup "" || { fail "Transit setup failed"; summary; exit 1; }

echo "== 1. RustFS on the external Transit mount, TLS with CA verification, AppRole"
app_ctx approle
if app_rustfs_up; then pass "RustFS started with vault-transit against vault.external.test over TLS"; else
  fail "RustFS did not become ready"; xk_rustfs_logs | tail -6 | cut -c1-220; summary; exit 1; fi
xk_bucket enc-bucket enc
xk_roundtrip "SSE-S3 object round-trips through the external server" enc-bucket obj1
xk_make_object pre.bin extkms-marker-pre
xk_put enc-bucket pre pre.bin
e="$(srv_audit "transit/encrypt/${KEY}")"; d="$(srv_audit "transit/decrypt/${KEY}")"
info "server audit log: ${e} encrypt and ${d} decrypt requests"
if [ "${e}" -ge 1 ] && [ "${d}" -ge 1 ]; then pass "wrapping happened on the external server"; else fail "no Transit requests seen on the server"; fi

echo "== 2. Least privilege: the RustFS identity, tested with its own login"
srv_ctx
tok="$(xk_bao write -field=token auth/approle/login role_id="$(grep '^XK_ROLE_ID=' "${XK_RUNDIR}/extkms-${APP}/compose.env" | cut -d= -f2)" secret_id=- <"${XK_RUNDIR}/extkms-${APP}/secrets/kms/secret-id")"
as_role() { BAO_TOKEN="${tok}" xk_bao "$@"; }
check_ok "allowed: transit encrypt on the one key" as_role write "transit/encrypt/${KEY}" plaintext=aGVsbG8=
check_ok "allowed: read the key and list the mount" as_role read "transit/keys/${KEY}"
check_ok "allowed: list transit/keys" as_role list transit/keys
denied() { # <description> <bao args...>: PASS when the server answers permission denied
  local d="$1" out
  shift
  out="$(BAO_TOKEN="${tok}" xk_bao "$@" 2>&1)"
  if grep -q "permission denied" <<<"${out}"; then pass "denied: ${d}"; else fail "not denied: ${d}"; fi
}
denied "rotate the key" write -f "transit/keys/${KEY}/rotate"
denied "create another key" write -f transit/keys/other type=aes256-gcm96
denied "change key config (allow deletion)" write "transit/keys/${KEY}/config" deletion_allowed=true
denied "delete the key" delete "transit/keys/${KEY}"
denied "export key material" read "transit/export/encryption-key/${KEY}"
denied "datakey endpoint (RustFS does not use it)" write -f "transit/datakey/plaintext/${KEY}"
denied "encrypt with another key" write transit/encrypt/other plaintext=aGVsbG8=
denied "read another KV path" read secret/data/other
denied "write a policy" write sys/policies/acl/evil policy=@/dev/null
denied "list auth methods" read sys/auth

echo "== 3. Token renewal: token_ttl 90 s, token_max_ttl 180 s, observed for 300 s"
app_ctx approle
t0="$(now_s)"
for target in 0 100 200 290; do
  while [ $(($(now_s) - t0)) -lt "${target}" ]; do sleep 2; done
  xk_roundtrip "PUT and GET at t=${target}s" enc-bucket "ren${target}"
done
logins="$(srv_audit 'auth/approle/login')"; renews="$(srv_audit 'auth/token/renew-self')"
info "server audit log: ${logins} AppRole logins, ${renews} token renewals in this run"
if [ "${renews}" -ge 1 ]; then pass "RustFS renewed its token on its own"; else fail "no renew-self calls seen"; fi
if [ "${logins}" -ge 3 ]; then pass "RustFS logged in again after the token hit its max TTL (${logins} logins)"; else fail "expected a new login after the 180 s max TTL (${logins} logins)"; fi

echo "== 4. Server restarted: sealed (Shamir), then unsealed by the operator"
use_srv
docker restart "${XK_PROJECT}-openbao" >/dev/null
xk_wait 60 xk_bao_api_up
if xk_bao_sealed; then pass "server is sealed after its restart"; else fail "server not sealed"; fi
app_ctx approle
if xk_get_ok enc-bucket pre pre.bin; then fail "encrypted object readable while the server is sealed"; else pass "encrypted object not readable while the server is sealed (fails closed)"; fi
xk_make_object new.bin extkms-marker-new
if xk_put enc-bucket new new.bin; then fail "PUT succeeded while the server is sealed"; else pass "encrypted PUT refused while the server is sealed"; fi
use_srv
srv_unseal
t1="$(now_s)"
app_ctx approle
if xk_wait 120 xk_get_ok enc-bucket pre pre.bin; then pass "reads work again $(($(now_s) - t1)) s after the unseal, RustFS not restarted"; else fail "RustFS did not recover after the unseal"; fi

echo "== 5. Server stopped, then started"
use_srv
docker stop "${XK_PROJECT}-openbao" >/dev/null
app_ctx approle
if xk_get_ok enc-bucket pre pre.bin; then fail "object readable with the server stopped"; else pass "object not readable with the server stopped"; fi
use_srv
docker start "${XK_PROJECT}-openbao" >/dev/null
xk_wait 60 xk_bao_api_up
srv_unseal
app_ctx approle
check_ok "reads work again after server start and unseal" xk_wait 120 xk_get_ok enc-bucket pre pre.bin

echo "== 6. TLS verification fails closed"
app_ctx approle
docker stop "${XK_PROJECT}-rustfs" >/dev/null
cp "${XK_STATE}/secrets/kms/ca.crt" "${XK_STATE}/secrets/kms/ca.good"
other="$(mktemp -d)"
xk_gen_ca "${other}"
cp "${other}/ca.crt" "${XK_STATE}/secrets/kms/ca.crt"
rm -rf "${other}"
xk_grant "${RUSTFS_UIDGID}" "${XK_STATE}/secrets/kms"
docker start "${XK_PROJECT}-rustfs" >/dev/null
sleep 25
if xk_rustfs_ready >/dev/null 2>&1 && xk_get_ok enc-bucket pre pre.bin; then fail "RustFS used the server with the wrong CA"; else pass "wrong CA: encrypted object not served"; fi
info "RustFS log: $(xk_rustfs_logs | grep -i 'tls\|certificate\|kms' | tail -1 | cut -c1-200)"
docker stop "${XK_PROJECT}-rustfs" >/dev/null
mv "${XK_STATE}/secrets/kms/ca.good" "${XK_STATE}/secrets/kms/ca.crt"
xk_grant "${RUSTFS_UIDGID}" "${XK_STATE}/secrets/kms"
xk_env_set XK_VAULT_ADDRESS "https://${SRV/#/rustfsha-extkms-}-openbao:8200"
docker rm -f "${XK_PROJECT}-rustfs" >/dev/null
xk_dc up -d rustfs >/dev/null
sleep 25
if xk_rustfs_ready >/dev/null 2>&1 && xk_get_ok enc-bucket pre pre.bin; then fail "RustFS accepted a certificate for the wrong host name"; else pass "host name not in the certificate: encrypted object not served"; fi
xk_env_set XK_VAULT_ADDRESS "https://vault.external.test:8200"
docker rm -f "${XK_PROJECT}-rustfs" >/dev/null
app_rustfs_up && check_ok "back to the right CA and name: reads work" xk_wait 60 xk_get_ok enc-bucket pre pre.bin

echo "== 7. Token file: expiry and replacement (non-renewable token, ttl 60 s)"
srv_ctx
mk_token() { xk_bao token create -policy=rustfs -ttl="$1" -renewable=false -field=token; }
use_app tokenfile
docker rm -f "${XK_PROJECT}-rustfs" >/dev/null 2>&1
srv_ctx
xk_secret_file "${XK_RUNDIR}/extkms-${APP}/secrets/kms/token" "$(mk_token 60s)"
use_app tokenfile
xk_grant "${RUSTFS_UIDGID}" "${XK_STATE}/secrets/kms"
if app_rustfs_up; then pass "RustFS started with RUSTFS_KMS_VAULT_TOKEN_FILE"; else fail "no start with a token file"; xk_rustfs_logs | tail -4 | cut -c1-200; fi
check_ok "reads work with the fresh token" xk_get_ok enc-bucket pre pre.bin
info "waiting 80 s for the token to expire"
sleep 80
if xk_get_ok enc-bucket pre pre.bin; then fail "object readable after the token expired"; else pass "token expired: encrypted object not readable (fails closed)"; fi
srv_ctx
xk_secret_file "${XK_RUNDIR}/extkms-${APP}/secrets/kms/token" "$(mk_token 1h)"
use_app tokenfile
xk_grant "${RUSTFS_UIDGID}" "${XK_STATE}/secrets/kms"
t2="$(now_s)"
if xk_wait 120 xk_get_ok enc-bucket pre pre.bin; then pass "new token file picked up after $(($(now_s) - t2)) s, no restart"; else fail "new token not picked up within 120 s"; fi

echo "== 8. Namespace (OpenBao namespaces; RUSTFS_KMS_VAULT_NAMESPACE)"
srv_ctx
if xk_bao namespace create team-a >/dev/null 2>&1; then
  if kms_setup team-a 1h 0; then
    use_app approle
    docker rm -f "${XK_PROJECT}-rustfs" >/dev/null 2>&1
    xk_env_set XK_VAULT_NAMESPACE team-a
    if app_rustfs_up; then
      xk_bucket ns-bucket enc
      xk_roundtrip "round trip with RUSTFS_KMS_VAULT_NAMESPACE=team-a" ns-bucket nsobj
      srv_ctx
      BAO_NAMESPACE=team-a
      export BAO_NAMESPACE
      info "encrypt requests in the namespace audit trail: $(xk_audit_count 'transit/encrypt/')"
      unset BAO_NAMESPACE
    else fail "RustFS not ready with a namespace"; xk_rustfs_logs | tail -4 | cut -c1-200; fi
  else fail "namespace setup failed"; fi
else
  note "namespace create is not available on this server; namespace support not tested"
fi

summary
