#!/usr/bin/env bash
# (a) Key exchange at the edge (client -> HAProxy) for each TLS mode.
# For every mode (classical, hybrid, strict) the script restarts only HAProxy with that mode and
# connects with OpenSSL 3.5 clients that offer different groups and TLS versions:
#   hybrid-capable : -groups X25519MLKEM768:X25519
#   classical      : -groups X25519
#   TLS 1.2        : -tls1_2
# Expected:
#   classical mode: no hybrid group is ever selected
#   hybrid mode   : hybrid for the hybrid-capable client, classical fallback otherwise, TLS 1.2 works
#   strict mode   : hybrid for the hybrid-capable client, classical client and TLS 1.2 client refused
# Method: openssl s_client prints "Negotiated TLS1.3 group". The tools image is pinned in lib.sh.
# Usage: ENC_TOPOLOGY=readonly|distributed edge-groups.sh [modes...]
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
MODES=("$@")
[ ${#MODES[@]} -gt 0 ] || MODES=(classical hybrid strict)
HOST=haproxy PORT=8443
START_MODE="${ENC_TLS_MODE:-hybrid}"

set_mode() {
  ( cd "${ENC_DIR}" && ./stack.sh mode "${ENC_TOPOLOGY}" "$1" >/dev/null 2>&1 ) || { fail "could not start stack in mode $1"; return 1; }
  # HAProxy has no healthcheck of its own; give it a moment to bind.
  sleep 3
}

expect() { # expect <label> <got> <expected-regex>
  if grep -Eq "^($3)$" <<<"$2"; then pass "$1: $2"; else fail "$1: got '$2', expected $3"; fi
}

for mode in "${MODES[@]}"; do
  echo "== mode: ${mode}"
  set_mode "${mode}" || continue
  hybrid_client="$(negotiated_group "${HOST}" "${PORT}" X25519MLKEM768:X25519)"
  classical_client="$(negotiated_group "${HOST}" "${PORT}" X25519)"
  p256_client="$(negotiated_group "${HOST}" "${PORT}" P-256)"
  hybrid_only_client="$(negotiated_group "${HOST}" "${PORT}" X25519MLKEM768)"
  tls12="$(tls_version "${HOST}" "${PORT}" -tls1_2)"
  tls13="$(tls_version "${HOST}" "${PORT}" -tls1_3)"
  case "${mode}" in
    classical)
      expect "hybrid-capable client falls to a classical group" "${hybrid_client}" "X25519|secp256r1|P-256"
      expect "classical client (X25519)" "${classical_client}" "X25519"
      expect "client offering only the hybrid group is refused" "${hybrid_only_client}" "NONE"
      expect "TLS 1.2 client accepted" "${tls12}" "TLSv1.2"
      ;;
    hybrid)
      expect "hybrid-capable client negotiates hybrid" "${hybrid_client}" "X25519MLKEM768"
      expect "classical client (X25519) falls back" "${classical_client}" "X25519"
      expect "P-256 only client falls back" "${p256_client}" "secp256r1|P-256"
      expect "hybrid-only client works" "${hybrid_only_client}" "X25519MLKEM768"
      expect "TLS 1.2 client accepted (classical ECDHE, not post-quantum)" "${tls12}" "TLSv1.2"
      ;;
    strict)
      expect "hybrid-capable client negotiates hybrid" "${hybrid_client}" "X25519MLKEM768"
      expect "classical client (X25519) refused" "${classical_client}" "NONE"
      expect "P-256 only client refused" "${p256_client}" "NONE"
      expect "TLS 1.2 client refused" "${tls12}" "NONE"
      expect "TLS 1.3 hybrid client served" "${tls13}" "TLSv1.3"
      ;;
  esac
  # Functional check: an HTTPS request through the edge returns 200 (readiness path).
  curve=X25519MLKEM768
  [ "${mode}" != classical ] || curve=X25519
  code="$(tools sh -c "curl -s -o /dev/null -w '%{http_code}' --cacert /certs/ca/ca.crt --curves ${curve} https://${HOST}:${PORT}/health/ready" 2>/dev/null)"
  expect "GET /health/ready through the edge with curve ${curve}" "${code}" "200"
done
# Leave the stack in the mode it had before.
set_mode "${START_MODE}" || true
summary
