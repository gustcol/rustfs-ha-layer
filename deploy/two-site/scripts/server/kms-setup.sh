#!/usr/bin/env bash
# Runs ON a server. Starts a throwaway OpenBao for this site, creates the Transit
# key, and restarts the site's RustFS container with the KMS overlay.
#   kms-setup.sh SITE [KEY_NAME]
# The OpenBao root token is generated here into mode 600 files and never printed.
set -euo pipefail
umask 077
site=${1:?site}
key=${2:-site-key-$site}
home=${TWOSITE_HOME:?TWOSITE_HOME}
image=${OPENBAO_IMAGE:-openbao/openbao:2.6.6}

docker image inspect "$image" >/dev/null
if [ ! -f "$home/creds/$site-kms.bao.env" ]; then
  tok="bao-$(openssl rand -hex 16)"
  printf 'BAO_DEV_ROOT_TOKEN_ID=%s\n' "$tok" >"$home/creds/$site-kms.bao.env"
  printf 'BAO_TOKEN=%s\n' "$tok" >"$home/creds/$site-kms.cli.env"
  printf '%s' "$tok" >"$home/creds/$site-kms.token"
  chmod 600 "$home"/creds/"$site"-kms.*.env "$home/creds/$site-kms.token"
fi
# BAO_UID/BAO_GID: the numeric user of the image's bao user
export KMS_DEFAULT_KEY="$key"
dc() {
  docker compose -p rustfsha-twosite -f "$home/compose/compose.site-$site.yml" -f "$home/compose/compose.kms-$site.yml" \
    --env-file "$home/etc/site.env" "$@"
}
dc up -d "bao-$site"
for _ in $(seq 1 30); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' "rustfsha-twosite-bao-$site")" = healthy ] && break
  sleep 1
done
b() { docker exec --env-file "$home/creds/$site-kms.cli.env" "rustfsha-twosite-bao-$site" bao "$@"; }
mounts=$(b secrets list -format=json)
case "$mounts" in *'"transit/"'*) ;; *) b secrets enable transit >/dev/null ;; esac
b read "transit/keys/$key" >/dev/null 2>&1 || b write -f "transit/keys/$key" type=aes256-gcm96 >/dev/null
# the token reaches RustFS as a file in the TLS volume, not as an environment variable
docker run --rm --network none --user 0:0 --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --security-opt no-new-privileges --memory 64m --pids-limit 64 \
  -v "rustfsha-twosite-$site-tls:/opt/tls" -v "$home/creds/$site-kms.token:/src-token:ro" "${HELPER_IMAGE:-alpine:3.23}" \
  sh -ec 'cp /src-token /opt/tls/kms-vault-token; chown 10001:10001 /opt/tls/kms-vault-token; chmod 400 /opt/tls/kms-vault-token'
dc up -d "rustfs-$site"
for _ in $(seq 1 60); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' "rustfsha-twosite-$site")" = healthy ] && { echo "site $site KMS ready (key $key)"; exit 0; }
  sleep 1
done
echo "RustFS did not become healthy" >&2
exit 1
