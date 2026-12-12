#!/usr/bin/env bash
# Shared test battery for the profiles where a cloud key seals OpenBao (shape a). Source it
# from a provider script that defines the hooks below, then call seal_battery.
#
# Hooks the provider script must define:
#   SEAL_TYPE               seal name OpenBao reports in "bao status" (awskms, azurekeyvault, gcpckms)
#   prov_emulator_stop      stop the cloud emulator (keys survive in its memory or volume)
#   prov_emulator_start     start it again and wait until it answers
#   prov_rotate_key         rotate the cloud key the way the provider does it
#   prov_wrong_cred         make the credential file wrong (the right one is kept aside)
#   prov_revoke_cred        revoke the credential on the provider side
#   prov_restore_cred       put a working credential back
#   prov_denied_op          try one operation outside the seal policy with the seal identity;
#                           exit 0 when the provider refused it
# Optional: prov_notes (prints extra facts at the end).
# shellcheck disable=SC2034

# seal_wait_unsealed <seconds>: seconds until OpenBao reports unsealed, or empty on timeout.
seal_wait_unsealed() {
  local limit="$1" t0 i
  t0="$(now_s)"
  for ((i = 0; i < limit; i++)); do
    if xk_bao_unsealed; then echo $(($(now_s) - t0)); return 0; fi
    # Docker's restart backoff can leave the container down for minutes; an orchestrator would
    # start it again, so do that here after 20 s instead of waiting for the next retry.
    if [ $((i % 20)) = 19 ] && [ "$(docker inspect -f '{{.State.Status}}' "${XK_PROJECT}-openbao" 2>/dev/null)" = exited ]; then
      docker start "${XK_PROJECT}-openbao" >/dev/null 2>&1
    fi
    sleep 1
  done
  return 1
}

seal_bao_restart() {
  docker restart "${XK_PROJECT}-openbao" >/dev/null
  xk_wait 60 xk_bao_api_up
}

seal_battery() {
  local enc=enc-bucket plain=plain-bucket secs

  echo "== 1. OpenBao initializes and unseals itself with the cloud key (${SEAL_TYPE})"
  xk_dc up -d openbao >/dev/null
  xk_wait 90 xk_bao_api_up || { fail "OpenBao API did not come up"; xk_bao_logs | tail -5 | cut -c1-200; return 1; }
  xk_bao_init_auto || { fail "operator init failed"; xk_bao_logs | tail -5 | cut -c1-200; return 1; }
  if secs="$(seal_wait_unsealed 60)"; then pass "OpenBao unsealed without any unseal key after init (${secs}s)"; else
    fail "OpenBao did not auto-unseal"; xk_bao_logs | grep -i "seal\|error" | tail -5 | cut -c1-220; return 1; fi
  check_eq "seal type reported by OpenBao" "${SEAL_TYPE}" "$(xk_bao_field type)"
  check_eq "recovery keys in use (auto-unseal mode)" "True" "$(xk_bao_field recovery_seal)"

  echo "== 2. RustFS SSE-S3 round trip through Transit inside this OpenBao"
  xk_bao_configure_transit "${XK_EXT_DIR}/common/policies/rustfs-transit.hcl" || { fail "Transit setup failed"; return 1; }
  xk_dc up -d rustfs >/dev/null
  if xk_wait 120 xk_rustfs_ready; then pass "RustFS 1.0.7 started with the vault-transit backend"; else
    fail "RustFS did not become ready"; xk_rustfs_logs | tail -5 | cut -c1-200; return 1; fi
  xk_bucket "${enc}" enc && xk_bucket "${plain}"
  xk_roundtrip "SSE-S3 object round-trips" "${enc}" obj1
  xk_make_object pre.bin extkms-marker-pre
  xk_put "${enc}" pre pre.bin
  xk_put "${plain}" ctl pre.bin
  check_eq "marker not in the data volume for encrypted objects (obj1 marker)" "0" "$(xk_marker_in_volume extkms-marker-obj1)"
  check_eq "positive control: marker of the unencrypted object is found in the volume" "1" "$(xk_marker_in_volume extkms-marker-pre)"
  local enc_calls dec_calls
  enc_calls="$(xk_audit_count "transit/encrypt/${XK_KMS_KEY}")"
  dec_calls="$(xk_audit_count "transit/decrypt/${XK_KMS_KEY}")"
  info "audit log: ${enc_calls} transit/encrypt and ${dec_calls} transit/decrypt requests"
  if [ "${enc_calls}" -ge 1 ] && [ "${dec_calls}" -ge 1 ]; then pass "data keys were wrapped and unwrapped by Transit"; else fail "no Transit calls seen"; fi

  echo "== 3. OpenBao restart: unseals by itself"
  seal_bao_restart
  if secs="$(seal_wait_unsealed 90)"; then pass "unsealed by itself after a container restart (${secs}s)"; else fail "not unsealed after restart"; fi
  check_ok "object written before the restart is readable" xk_get_ok "${enc}" pre pre.bin

  echo "== 4. Cloud emulator stopped while OpenBao is running"
  prov_emulator_stop
  sleep 5
  if xk_bao_unsealed; then pass "running OpenBao stays unsealed with the cloud key unreachable"; else fail "running OpenBao sealed itself"; fi
  xk_roundtrip "PUT and GET still work while OpenBao runs and the cloud key is unreachable" "${enc}" obj2
  info "waiting 75 s to see whether OpenBao reacts to the unreachable key on its own"
  sleep 75
  if xk_bao_unsealed; then pass "still unsealed after 75 s without the cloud key"; else fail "OpenBao sealed after 75 s"; fi
  info "seal related log lines in that window: $(xk_bao_logs | grep -ci 'seal.*\(fail\|error\|unhealthy\)')"

  echo "== 5. OpenBao restarts while the cloud key is unreachable"
  docker restart "${XK_PROJECT}-openbao" >/dev/null 2>&1
  sleep 30
  if xk_bao_unsealed; then fail "OpenBao is unsealed although the cloud key is unreachable"; else
    pass "OpenBao does not come up unsealed while the cloud key is unreachable"; fi
  info "container state: $(docker inspect -f '{{.State.Status}} (restarts: {{.RestartCount}})' "${XK_PROJECT}-openbao")"
  info "last log line: $(xk_bao_logs | grep -v '^{' | tail -1 | cut -c1-200)"
  if xk_get_ok "${enc}" pre pre.bin; then fail "object readable while OpenBao is down"; else pass "encrypted object not readable while OpenBao is down (fails closed)"; fi
  xk_make_object new.bin extkms-marker-new
  if xk_put "${enc}" new new.bin; then fail "encrypted PUT succeeded while OpenBao is down"; else pass "encrypted PUT refused while OpenBao is down"; fi
  prov_emulator_start
  if secs="$(seal_wait_unsealed 240)"; then pass "OpenBao unsealed by itself once the cloud key is reachable again (${secs}s, restart policy)"; else
    fail "OpenBao did not unseal after the emulator came back"; fi
  check_ok "object readable again, RustFS needed no restart" xk_wait 90 xk_get_ok "${enc}" pre pre.bin

  echo "== 6. Cloud key rotation"
  prov_rotate_key
  seal_bao_restart
  if secs="$(seal_wait_unsealed 90)"; then pass "OpenBao unseals after the cloud key was rotated (${secs}s)"; else fail "no unseal after rotation"; fi
  check_ok "object written before the rotation is readable" xk_wait 60 xk_get_ok "${enc}" pre pre.bin
  xk_roundtrip "new object after the rotation round-trips" "${enc}" obj3

  echo "== 7. Wrong or revoked credential fails closed"
  prov_wrong_cred
  docker restart "${XK_PROJECT}-openbao" >/dev/null 2>&1
  sleep 20
  if xk_bao_unsealed; then fail "OpenBao unsealed with a wrong credential"; else pass "OpenBao does not unseal with a wrong credential"; fi
  if xk_get_ok "${enc}" pre pre.bin; then fail "object readable with OpenBao sealed (wrong credential)"; else pass "encrypted object not readable (wrong credential)"; fi
  prov_restore_cred
  if secs="$(seal_wait_unsealed 240)"; then pass "unsealed again with a working credential (${secs}s)"; else fail "no unseal with the restored credential"; fi
  prov_revoke_cred
  docker restart "${XK_PROJECT}-openbao" >/dev/null 2>&1
  sleep 20
  if xk_bao_unsealed; then fail "OpenBao unsealed with a revoked credential"; else pass "OpenBao does not unseal after the credential was revoked at the provider"; fi
  prov_restore_cred
  if secs="$(seal_wait_unsealed 240)"; then pass "unsealed again after a new credential was issued (${secs}s)"; else fail "no unseal after reissuing the credential"; fi
  check_ok "object readable after recovery" xk_wait 60 xk_get_ok "${enc}" pre pre.bin

  echo "== 8. The seal identity cannot do more than the seal needs"
  prov_denied_op
  case $? in
    0) pass "provider refused an operation outside the seal policy" ;;
    77) note "the emulator does not enforce authorization, so a denied operation cannot be shown here" ;;
    *) fail "operation outside the policy was allowed" ;;
  esac

  if declare -F prov_notes >/dev/null; then prov_notes; fi
}
