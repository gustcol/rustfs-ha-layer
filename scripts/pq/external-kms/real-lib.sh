#!/usr/bin/env bash
# Shared part of the real-account tests. Source after lib.sh and seal-battery.sh.
# shellcheck disable=SC2034
#
# These scripts create NOTHING in a cloud account. They use one existing symmetric key through
# a credential the owner supplies as a file, and run the local containers (OpenBao, RustFS) that
# prove the key hierarchy: init and auto-unseal, Transit and an SSE-S3 round trip, restart and
# unseal again, and a negative check with a key name that does not exist. Cloud side effects are
# read and crypto calls only (key description, Encrypt, Decrypt), which show up in the provider's
# audit log and in the request bill (a few requests).
#
# REAL_DRY_RUN=1 prints what would happen and validates the compose files without starting
# anything or contacting the provider.

real_need() { # <variable name>...: every input must be set
  local v missing=0
  for v in "$@"; do
    if [ -z "${!v:-}" ]; then echo "missing input: ${v}" >&2; missing=1; fi
  done
  [ "${missing}" -eq 0 ]
}

# real_cred_file <var-name>: the file must exist, be a regular file and not be readable by others.
real_cred_file() {
  local f="${!1:-}" mode
  [ -f "${f}" ] || { echo "${1}: file not found" >&2; return 1; }
  mode="$(stat -c '%a' "${f}" 2>/dev/null || stat -f '%Lp' "${f}")"
  case "${mode}" in
    400|600) return 0 ;;
    *) echo "${1}: mode is ${mode}, expected 600 or 400" >&2; return 1 ;;
  esac
}

# real_battery <seal-type> <wrong-key-env-hook>: the checks, run after the provider script has
# set XK_FILES and the provider variables in compose.env.
real_battery() {
  local seal="$1" enc=enc-bucket secs
  echo "== 1. OpenBao initializes and unseals with the real key (${seal})"
  xk_gen_ca "${XK_STATE}/certs/ca"
  xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/openbao" openbao "DNS:openbao,DNS:localhost,IP:127.0.0.1"
  xk_grant "${OPENBAO_UIDGID}" "${XK_STATE}/certs/openbao"
  xk_dc up -d openbao >/dev/null
  xk_wait 90 xk_bao_api_up || { fail "OpenBao did not start"; xk_bao_logs | tail -5 | cut -c1-220; return 1; }
  xk_bao_init_auto || { fail "operator init failed (permissions on the key?)"; xk_bao_logs | tail -5 | cut -c1-220; return 1; }
  if secs="$(seal_wait_unsealed 60)"; then pass "auto-unsealed with the real key (${secs}s)"; else fail "not unsealed"; return 1; fi
  check_eq "seal type" "${seal}" "$(xk_bao_field type)"
  echo "== 2. Transit and SSE-S3 round trip"
  xk_bao_configure_transit "${XK_EXT_DIR}/common/policies/rustfs-transit.hcl" || { fail "Transit setup failed"; return 1; }
  xk_dc up -d rustfs >/dev/null
  xk_wait 120 xk_rustfs_ready || { fail "RustFS not ready"; return 1; }
  xk_bucket "${enc}" enc
  xk_roundtrip "SSE-S3 object round-trips" "${enc}" obj1
  xk_make_object pre.bin extkms-marker-pre
  xk_put "${enc}" pre pre.bin
  echo "== 3. OpenBao restart unseals by itself"
  docker restart "${XK_PROJECT}-openbao" >/dev/null
  xk_wait 60 xk_bao_api_up
  if secs="$(seal_wait_unsealed 90)"; then pass "unsealed by itself after a restart (${secs}s)"; else fail "no unseal after restart"; fi
  check_ok "object written before the restart is readable" xk_wait 60 xk_get_ok "${enc}" pre pre.bin
  echo "== 4. A key name that does not exist fails closed"
  real_wrong_key
}
