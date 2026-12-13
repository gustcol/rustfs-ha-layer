#!/usr/bin/env bash
# Runs ON a server. Prepares one site: directories, generated credentials,
# endpoint config, and the named volumes (owned by the container user).
#
# usage: prepare-site.sh SITE(a|b) SITE_BIND_IP A_IP B_IP RELAY_GATEWAY
# Expects ca.crt, site-<SITE>.crt and site-<SITE>.key already in $TWOSITE_HOME/tls.
set -euo pipefail
umask 077

site=${1:?site a|b}
bind_ip=${2:?bind ip}
a_ip=${3:?site A ip}
b_ip=${4:?site B ip}
gw=${5:-172.30.200.1}
port=${S3_PORT:-39400}
home=${TWOSITE_HOME:?TWOSITE_HOME}
image=${RUSTFS_IMAGE:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}
helper_image=${HELPER_IMAGE:-alpine:3.23}

case "$bind_ip" in 0.0.0.0 | "" | "::") echo "refusing wildcard bind address" >&2; exit 2 ;; esac

mkdir -p "$home"/{etc,creds,tls,manifests,results,run,scripts,compose,metrics}
chmod 700 "$home" "$home/creds" "$home/tls"

docker image inspect "$image" >/dev/null
docker image inspect "$helper_image" >/dev/null

if [ -n "$(ss -ltn "sport = :$port" | grep LISTEN || true)" ]; then
  echo "port $port already in use on this host" >&2
  exit 3
fi

rand() { openssl rand -hex "$1"; }

gen_pair() { # name prefix
  local prefix=$2 f="$home/creds/$1.env"
  [ -e "$f" ] && return 0
  local ak sk
  ak="${prefix}$(rand 8 | tr 'a-f' 'A-F')"
  sk=$(rand 20)
  printf 'ACCESS_KEY=%s\nSECRET_KEY=%s\n' "$ak" "$sk" >"$f"
  chmod 600 "$f"
}

gen_pair "$site-root" "RT"
gen_pair "$site-app" "AP"
gen_pair "$site-repl" "RP"

# IAM master key: encrypts the IAM records (user secrets, policies) on the data drives.
# One per site, kept in creds/ (mode 600), copied into the TLS volume for the wrapper
# in the compose file. Back it up; without it the IAM records cannot be read.
f="$home/creds/$site-iam.key"
if [ ! -e "$f" ]; then
  rand 32 >"$f"
  chmod 600 "$f"
fi

cat >"$home/etc/site.env" <<ENV
TWOSITE_HOME=$home
SITE_BIND_IP=$bind_ip
S3_PORT=$port
RELAY_GATEWAY=$gw
RELAY_SUBNET=${gw%.*}.0/24
APPARMOR_PROFILE=${APPARMOR_PROFILE:-rustfs-hardening-default}
ENV
chmod 644 "$home/etc/site.env"

cat >"$home/etc/endpoints.env" <<ENV
A_ENDPOINT=https://$a_ip:$port
B_ENDPOINT=https://$b_ip:$port
CA=$home/tls/ca.crt
ENV

for v in data tls logs; do
  docker volume create --label com.docker.compose.project=rustfsha-twosite \
    --label "com.docker.compose.volume=rustfsha-twosite-$site-$v" "rustfsha-twosite-$site-$v" >/dev/null
done

# One-shot helper: copy TLS files into the TLS volume, hand the volumes to uid 10001.
docker run --rm --name "rustfsha-twosite-init-$site" --network none \
  --user 0:0 --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --security-opt no-new-privileges --memory 64m --cpus 0.5 --pids-limit 64 \
  -v "rustfsha-twosite-$site-data:/data" -v "rustfsha-twosite-$site-logs:/logs" \
  -v "rustfsha-twosite-$site-tls:/opt/tls" -v "$home/tls:/src:ro" \
  -v "$home/creds/$site-iam.key:/src-iam:ro" -v "$home/creds/$site-root.env:/src-root:ro" \
  -v "$home/scripts/server/iam-key-entrypoint.sh:/src-wrap:ro" \
  "$helper_image" sh -ec "
    cp /src/ca.crt /opt/tls/ca.crt
    cp /src/site-$site.crt /opt/tls/rustfs_cert.pem
    cp /src/site-$site.key /opt/tls/rustfs_key.pem
    cp /src-iam /opt/tls/iam-master.key
    cp /src-wrap /opt/tls/iam-key-entrypoint.sh
    sed -n 's/^ACCESS_KEY=//p' /src-root | tr -d '\\n' >/opt/tls/root-access-key
    sed -n 's/^SECRET_KEY=//p' /src-root | tr -d '\\n' >/opt/tls/root-secret-key
    chown -R 10001:10001 /data /logs /opt/tls
    chmod 644 /opt/tls/ca.crt /opt/tls/rustfs_cert.pem
    chmod 600 /opt/tls/rustfs_key.pem
    chmod 444 /opt/tls/iam-key-entrypoint.sh
    chmod 400 /opt/tls/iam-master.key /opt/tls/root-access-key /opt/tls/root-secret-key"

echo "site $site prepared"
