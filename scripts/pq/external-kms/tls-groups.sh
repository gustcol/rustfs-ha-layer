#!/usr/bin/env bash
# Read-only TLS handshakes to the public endpoints that the external KMS profiles talk to, from
# a container with OpenSSL 3.5 or newer. No credentials, no request after the handshake: the
# connection is closed as soon as the handshake is done. For each host the script records the
# key exchange group negotiated when the client offers (1) the default list of this OpenSSL,
# (2) the hybrid group only, (3) classical groups only. Nothing is created in any account.
# Usage: tls-groups.sh [host ...]   (default: the list below)
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
xk_require_docker || exit 2
HOSTS=("$@")
if [ "${#HOSTS[@]}" -eq 0 ]; then
  HOSTS=(
    kms.us-east-1.amazonaws.com
    kms.eu-west-1.amazonaws.com
    kms-fips.us-east-1.amazonaws.com
    sts.amazonaws.com
    login.microsoftonline.com
    vault.azure.net
    management.azure.com
    cloudkms.googleapis.com
    oauth2.googleapis.com
  )
fi
echo "OpenSSL in the probe container: $(docker run --rm --entrypoint openssl "${TOOLS_IMAGE}" version)"
printf '%-34s %-22s %-22s %-22s\n' host default hybrid-only classical-only
probe() { # <host> <groups|"">
  local host="$1" groups="$2" out
  out="$(docker run --rm --entrypoint sh "${TOOLS_IMAGE}" -c '
    h="$1"; g="$2"
    if [ -n "$g" ]; then set -- -groups "$g"; else set --; fi
    timeout 15 openssl s_client -connect "$h:443" -servername "$h" -tls1_3 "$@" </dev/null 2>&1' sh "${host}" "${groups}")"
  if grep -q "^Negotiated TLS1.3 group:" <<<"${out}"; then grep "^Negotiated TLS1.3 group:" <<<"${out}" | head -1 | sed 's/.*group: *//; s/^<NULL>$/refused/'
  elif grep -q "Cipher is (NONE)" <<<"${out}"; then echo "refused"
  elif grep -q "Peer Temp Key" <<<"${out}"; then grep "Peer Temp Key" <<<"${out}" | head -1 | sed 's/.*Key: *//; s/, [0-9]* bits//; s/, /:/g; s/^<NULL>$/refused/'
  elif grep -qi "no route\|Name or service not known\|getaddrinfo\|Temporary failure\|unable to connect\|Connection refused\|timed out" <<<"${out}"; then echo "unreachable"
  else echo "no handshake"; fi
}
for h in "${HOSTS[@]}"; do
  printf '%-34s %-22s %-22s %-22s\n' "${h}" "$(probe "${h}" "")" "$(probe "${h}" X25519MLKEM768)" "$(probe "${h}" X25519:secp256r1)"
done
