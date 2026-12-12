#!/usr/bin/env bash
# (f) Key exchange between RustFS and OpenBao.
#  1. Listener check: openssl s_client with a hybrid-capable offer (served) and with a classical-only
#     offer (refused: the listener offers only X25519MLKEM768 and TLS 1.3) against openbao:8200.
#  2. Capture: tcpdump in the OpenBao network namespace on port 8200 while a RustFS node is
#     restarted (it opens new TLS connections to OpenBao for AppRole login, the health check and
#     the first key operations). The ServerHello key_share group of every connection that comes
#     from RustFS is printed; 0x11ec = X25519MLKEM768.
# Usage: ENC_TOPOLOGY=readonly|distributed kms-hop-group.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
NODE="${ENC_WRITE_HOST}"

ENC_TOOLS_NET="${ENC_NET_KMS}"
h="$(negotiated_group openbao 8200 X25519MLKEM768:X25519)"
check_eq "OpenBao listener, hybrid-capable client" X25519MLKEM768 "${h}"
c="$(negotiated_group openbao 8200 X25519)"
ENC_TOOLS_NET=""
check_eq "OpenBao listener is hybrid-only: a classical-only client is refused (tls_key_exchange_preferences)" NONE "${c}"

capture_start "${P}-cap-kms" "${P}-openbao" 8200 40
docker restart "${P}-${NODE}" >/dev/null
for _ in $(seq 1 60); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' "${P}-${NODE}")" = healthy ] && break
  sleep 1
done
s3 "${NODE}" s3api put-object --bucket kms-hop --key x --body /dev/null >/dev/null 2>&1 || true
out="$(capture_result "${P}-cap-kms")"
# Connections from RustFS only: the OpenBao healthcheck connects from 127.0.0.1.
sel="$(hello_summary <<<"${out}" | grep -E "^${P}-${NODE} -> " || true)"
if [ -z "${sel}" ]; then fail "RustFS -> OpenBao: no TLS handshake captured"; else
  echo "${sel}" | sort | uniq -c | sed 's/^/      /'
  bad="$(grep -vc ' X25519MLKEM768$' <<<"${sel}")"
  total="$(grep -c . <<<"${sel}")"
  if [ "${bad}" -eq 0 ]; then pass "RustFS -> OpenBao: ${total} handshakes, all X25519MLKEM768"; else fail "RustFS -> OpenBao: ${bad} of ${total} handshakes not hybrid"; fi
fi
summary
