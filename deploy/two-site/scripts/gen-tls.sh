#!/usr/bin/env bash
# Generate a private CA and one leaf certificate per site (ECDSA P-256).
# Run on the workstation; copy only <outdir>/ca.crt plus the site's leaf files
# to each server (see prepare-site.sh). The CA key stays in <outdir>.
#
# usage: gen-tls.sh OUTDIR SITE_A_LAN_IP SITE_B_LAN_IP RELAY_GATEWAY_IP
set -euo pipefail
umask 077

out=${1:?outdir}
ip_a=${2:?site A LAN ip}
ip_b=${3:?site B LAN ip}
gw=${4:?relay gateway ip}

mkdir -p "$out"
cd "$out"

openssl ecparam -name prime256v1 -genkey -noout -out ca.key
openssl req -x509 -new -key ca.key -sha256 -days 7 -subj "/CN=rustfsha-twosite test CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -out ca.crt

for site in a b; do
  if [ "$site" = a ]; then ip=$ip_a; else ip=$ip_b; fi
  openssl ecparam -name prime256v1 -genkey -noout -out "site-$site.key.sec1"
  openssl pkcs8 -topk8 -nocrypt -in "site-$site.key.sec1" -out "site-$site.key"
  rm -f "site-$site.key.sec1"
  openssl req -new -key "site-$site.key" -subj "/CN=rustfsha-twosite-$site" -out "site-$site.csr"
  cat >"site-$site.ext" <<EXT
basicConstraints=CA:FALSE
keyUsage=digitalSignature
extendedKeyUsage=serverAuth
subjectAltName=IP:$ip,IP:$gw,IP:127.0.0.1,DNS:localhost,DNS:rustfsha-twosite-$site
EXT
  openssl x509 -req -in "site-$site.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 7 -sha256 \
    -extfile "site-$site.ext" -out "site-$site.crt"
  rm -f "site-$site.csr" "site-$site.ext"
done
rm -f ca.srl
echo "wrote CA and leaf certificates in $out"
