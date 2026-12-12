#!/usr/bin/env bash
# Generate a throwaway private CA and ECDSA P-256 leaf certificates for the
# encrypted RustFS stacks. Output goes to ./certs (gitignored).
#
# Usage: ./gen-certs.sh [--force] [--out DIR] [--days N]
#   EXTRA_SANS="DNS:lb.example.test,IP:192.0.2.5"  adds SANs to every leaf.
#
# Layout written under DIR:
#   ca/ca.crt, ca/ca.key
#   <rustfs-node>/rustfs_cert.pem rustfs_key.pem ca.crt   (RUSTFS_TLS_PATH layout)
#   haproxy/haproxy.pem (cert + key, for "bind ... crt"), haproxy/ca.crt
#   openbao/tls.crt tls.key ca.crt
#
# Key files are mode 0640 and the directories 0750; stack.sh init/up gives them to the
# dedicated group ENC_SECRET_GID (default 10443), which the containers join (group_add). This is test material:
# for a real deployment issue certificates from your own PKI and mount them
# through your secret store with the right ownership.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${HERE}/certs"
DAYS=825
FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1 ;;
    --out) OUT="$2"; shift ;;
    --days) DAYS="$2"; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

# Every service that terminates TLS. Names double as DNS SANs.
RUSTFS_NODES=(writer replica0 replica1 replica2 replica3 node0 node1 node2 node3)
EXTRA="${EXTRA_SANS:-}"

if [ -e "${OUT}/ca/ca.crt" ] && [ "$FORCE" -ne 1 ]; then
  echo "certificates already exist in ${OUT} (use --force to regenerate)"
  exit 0
fi

command -v openssl >/dev/null || { echo "openssl not found" >&2; exit 1; }
rm -rf "${OUT}"
umask 027
mkdir -p "${OUT}/ca"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# CA: P-256, name-constrained is not used so that it stays usable with any
# OpenSSL/LibreSSL; it is only trusted by this test deployment.
openssl ecparam -name prime256v1 -genkey -noout -out "${OUT}/ca/ca.key"
cat >"${WORK}/ca.ext" <<EXT
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
EXT
openssl req -new -x509 -key "${OUT}/ca/ca.key" -sha256 -days "${DAYS}" \
  -subj "/CN=rustfs-enc-test-ca" -extensions v3_ca \
  -config <(printf '[req]\ndistinguished_name=dn\nx509_extensions=v3_ca\nprompt=no\n[dn]\nCN=rustfs-enc-test-ca\n[v3_ca]\nbasicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n') \
  -out "${OUT}/ca/ca.crt"

issue_leaf() {
  # issue_leaf <name> <dir> <extra DNS names...>
  local name="$1" dir="$2"; shift 2
  local san="DNS:${name},DNS:localhost,IP:127.0.0.1" d
  for d in "$@"; do san="${san},DNS:${d}"; done
  [ -n "${EXTRA}" ] && san="${san},${EXTRA}"
  mkdir -p "${dir}"
  openssl ecparam -name prime256v1 -genkey -noout -out "${dir}/leaf.key"
  openssl req -new -key "${dir}/leaf.key" -subj "/CN=${name}" -out "${WORK}/${name}.csr"
  cat >"${WORK}/${name}.ext" <<EXT
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=${san}
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
EXT
  openssl x509 -req -in "${WORK}/${name}.csr" -CA "${OUT}/ca/ca.crt" -CAkey "${OUT}/ca/ca.key" \
    -CAcreateserial -CAserial "${WORK}/ca.srl" -sha256 -days "${DAYS}" \
    -extfile "${WORK}/${name}.ext" -out "${dir}/leaf.crt" 2>/dev/null
}

# RustFS nodes: RUSTFS_TLS_PATH layout.
for n in "${RUSTFS_NODES[@]}"; do
  d="${OUT}/${n}"
  issue_leaf "$n" "$d"
  mv "${d}/leaf.crt" "${d}/rustfs_cert.pem"
  mv "${d}/leaf.key" "${d}/rustfs_key.pem"
  cp "${OUT}/ca/ca.crt" "${d}/ca.crt"
done

# HAProxy frontend certificate (cert and key in one file).
issue_leaf haproxy "${OUT}/haproxy" lb
cat "${OUT}/haproxy/leaf.crt" "${OUT}/haproxy/leaf.key" >"${OUT}/haproxy/haproxy.pem"
rm -f "${OUT}/haproxy/leaf.crt" "${OUT}/haproxy/leaf.key"
cp "${OUT}/ca/ca.crt" "${OUT}/haproxy/ca.crt"

# OpenBao listener certificate.
issue_leaf openbao "${OUT}/openbao" openbao1 openbao2 openbao3 openbao-seal
mv "${OUT}/openbao/leaf.crt" "${OUT}/openbao/tls.crt"
mv "${OUT}/openbao/leaf.key" "${OUT}/openbao/tls.key"
cp "${OUT}/ca/ca.crt" "${OUT}/openbao/ca.crt"

# The CA key is only needed to issue; keep it owner-only.
chmod 0600 "${OUT}/ca/ca.key"
find "${OUT}" -type d -exec chmod 0750 {} +
find "${OUT}" -type f ! -path "${OUT}/ca/ca.key" -exec chmod 0640 {} +
echo "wrote CA and $(( ${#RUSTFS_NODES[@]} + 2 )) leaf certificates to ${OUT}"
