#!/usr/bin/env bash
# Which HAProxy images negotiate X25519MLKEM768 on the bind side AND on the
# server side? For each image this starts a throwaway openssl s_server backend
# (hybrid capable), a HAProxy with ssl-default-bind-curves and
# ssl-default-server-curves set to the hybrid group, then:
#   bind side:   openssl s_client -groups X25519MLKEM768 against HAProxy
#   server side: tcpdump inside the HAProxy network namespace, ServerHello
#                key_share group read with tshark (0x11ec = X25519MLKEM768)
# Usage: haproxy-image-matrix.sh [image ...]
# Needs: docker, ./deploy/encryption/certs (run gen-certs.sh first).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

IMAGES=("$@")
[ ${#IMAGES[@]} -gt 0 ] || IMAGES=(haproxy:2.6-alpine haproxy:2.8-alpine haproxy:3.0.30-alpine haproxy:3.0-bookworm haproxy:3.2-alpine haproxy:3.3-alpine)
[ -f "${ENC_DIR}/certs/ca/ca.crt" ] || "${ENC_DIR}/gen-certs.sh"

RUN="pqmatrix$$"
NET="${RUN}-net"
CFG="$(mktemp -d)"
cleanup() {
  docker rm -f "${RUN}-be" "${RUN}-hp" >/dev/null 2>&1 || true
  docker network rm "${NET}" >/dev/null 2>&1 || true
  rm -rf "${CFG}"
}
trap cleanup EXIT
docker network create "${NET}" >/dev/null

cat >"${CFG}/haproxy.cfg" <<'HCFG'
global
    ssl-default-bind-curves X25519MLKEM768
    ssl-default-server-curves X25519MLKEM768
defaults
    mode http
    timeout connect 3s
    timeout client 15s
    timeout server 15s
frontend fe
    bind *:8443 ssl crt /certs/haproxy/haproxy.pem
    default_backend be
backend be
    server s1 be:9443 ssl verify required ca-file /certs/ca/ca.crt verifyhost writer sni str(writer)
HCFG

# Backend: OpenSSL 3.5 s_server offering the hybrid group first.
docker run -d --name "${RUN}-be" --network "${NET}" --network-alias be -v "${ENC_DIR}/certs:/certs:ro" "${TOOLS_IMAGE}" \
  openssl s_server -accept 9443 -cert /certs/writer/rustfs_cert.pem -key /certs/writer/rustfs_key.pem \
  -groups X25519MLKEM768:X25519 -www >/dev/null

for img in "${IMAGES[@]}"; do
  echo "== ${img}"
  docker pull -q "${img}" >/dev/null 2>&1 || { fail "${img}: pull failed"; continue; }
  ver="$(docker run --rm "${img}" haproxy -vv 2>&1 | grep -E -m1 '^Running on (OpenSSL|SSL library) version' | sed 's/.*: *//')"
  hpv="$(docker run --rm "${img}" haproxy -v 2>&1 | head -1 | cut -d' ' -f1-3)"
  info "${hpv}; TLS library: ${ver}"
  docker rm -f "${RUN}-hp" >/dev/null 2>&1
  if ! docker run -d --name "${RUN}-hp" --network "${NET}" --user root -v "${ENC_DIR}/certs:/certs:ro" \
    -v "${CFG}/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" "${img}" >/dev/null; then
    fail "${img}: cannot start"; continue
  fi
  sleep 2
  if [ "$(docker inspect -f '{{.State.Running}}' "${RUN}-hp" 2>/dev/null)" != "true" ]; then
    fail "${img}: HAProxy exited: $(docker logs "${RUN}-hp" 2>&1 | grep -i 'alert\|unable\|unknown' | head -2 | tr '\n' ' ')"; continue
  fi
  # Capture in the HAProxy network namespace while a client connects.
  docker run --rm --net "container:${RUN}-hp" --cap-add NET_RAW --cap-add NET_ADMIN -v "${ENC_DIR}/certs:/certs:ro" "${TOOLS_IMAGE}" sh -c '
    timeout 8 tcpdump -i eth0 -w /tmp/c.pcap -s 0 "tcp port 9443" >/dev/null 2>&1 &
    sleep 1
    printf "GET / HTTP/1.1\\r\\nHost: writer\\r\\nConnection: close\\r\\n\\r\\n" \
      | openssl s_client -connect 127.0.0.1:8443 -servername writer -CAfile /certs/ca/ca.crt -groups X25519MLKEM768 2>&1 \
      | sed -n "s/.*Negotiated TLS1.3 group: */BIND_GROUP=/p" | head -1
    sleep 1; wait
    tshark -r /tmp/c.pcap -Y "tls.handshake.type==2" -T fields -e tls.handshake.extensions_key_share_group 2>/dev/null | head -1 | sed "s/^/SERVER_SHARE=/"
  ' >"${CFG}/out.txt" 2>&1
  bind_group="$(sed -n 's/^BIND_GROUP=//p' "${CFG}/out.txt")"
  share="$(sed -n 's/^SERVER_SHARE=//p' "${CFG}/out.txt")"
  if [ "${bind_group}" = "X25519MLKEM768" ]; then pass "${img} bind side negotiated ${bind_group}"; else fail "${img} bind side (got: ${bind_group:-none})"; fi
  if [ "${share}" = "4588" ]; then pass "${img} server side ServerHello key_share 0x11ec (X25519MLKEM768)"; else fail "${img} server side (key_share: ${share:-none})"; fi
done
summary
