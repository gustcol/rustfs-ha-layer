#!/usr/bin/env bash
# Prepare the four-node stack: data directories owned by uid 10001, a .env with
# generated credentials (mode 600), two short-lived self-signed certificates.
# Run as a user that may chown (root). Safe to re-run: it never overwrites .env.
set -euo pipefail
cd "$(dirname "$0")"
for n in 1 2 3 4; do mkdir -p "data/n$n/d0" "data/n$n/d1"; done
mkdir -p data/kms certs secrets
chown -R 10001:10001 data
if [ ! -f .env ]; then
  umask 077
  {
    echo "RUSTFS_ACCESS_KEY=$(openssl rand -hex 12)"
    echo "RUSTFS_SECRET_KEY=$(openssl rand -hex 24)"
    echo "KMS_DEFAULT_KEY_ID=ha-observ-default"
  } > .env
  chmod 600 .env
fi
if [ ! -f secrets/grafana_admin_password ]; then
  ( umask 077; openssl rand -hex 16 > secrets/grafana_admin_password )
  # Grafana runs as uid 472. When this runs as root, hand the file over and keep it 0400.
  if [ "$(id -u)" = 0 ]; then chown 472:0 secrets/grafana_admin_password; else chmod 0644 secrets/grafana_admin_password; fi
fi
grep -q '^KMS_LOCAL_MASTER_KEY=' .env || echo "KMS_LOCAL_MASTER_KEY=$(openssl rand -hex 32)" >> .env
mkcert() { # name days
  openssl req -x509 -newkey rsa:2048 -nodes -days "$2" -subj "/CN=haproxy" \
    -addext "subjectAltName=DNS:haproxy" -keyout "certs/$1.key" -out "certs/$1.crt" 2>/dev/null
  cat "certs/$1.crt" "certs/$1.key" > "certs/$1.pem"
  chmod 644 "certs/$1.pem"; rm -f "certs/$1.key" "certs/$1.crt"
}
[ -f certs/short.pem ] || mkcert short 2     # under the 3 day limit of CertificateExpiresVerySoon
[ -f certs/medium.pem ] || mkcert medium 10  # under the 14 day limit of CertificateExpiresSoon
echo "prepared"
