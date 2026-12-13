#!/usr/bin/env bash
# Integration modes for components that had no integration check. Sourced by integration.sh,
# which provides the globals used here (here, root, work, P, APPARMOR, NET_PREFIX, mode, start),
# copy_tree, compose_tree, step and the diag/down hooks. Do not run this file.
# shellcheck shell=bash
# shellcheck disable=SC2154,SC2329  # the globals above come from integration.sh; diag and down are called from its EXIT trap

# remove_by_prefix PREFIX: containers, volumes and networks whose name starts with PREFIX. Only the
# names this run chose are matched, never a bare "rustfs".
remove_by_prefix() {
  local pre="$1" ids
  mapfile -t ids < <(docker ps -aq --filter "name=^${pre}")
  if [[ ${#ids[@]} -gt 0 ]]; then docker rm -f -v "${ids[@]}" >/dev/null 2>&1; fi
  mapfile -t ids < <(docker volume ls -q --filter "name=^${pre}")
  if [[ ${#ids[@]} -gt 0 ]]; then docker volume rm -f "${ids[@]}" >/dev/null 2>&1; fi
  mapfile -t ids < <(docker network ls -q --filter "name=^${pre}")
  if [[ ${#ids[@]} -gt 0 ]]; then docker network rm "${ids[@]}" >/dev/null 2>&1; fi
  return 0
}

# patch_distributed: in the work copy of deploy/compose/distributed.yaml, give HAProxy the file
# limit it needs on stock Linux and, when a profile is set, run every container under it.
patch_distributed() {
  local f="${work}/tree/deploy/compose/distributed.yaml"
  sed -i.bak '/^  haproxy:$/a\    ulimits: {nofile: {soft: 200000, hard: 200000}}' "${f}" && rm -f "${f}.bak"
  if [[ -n "${APPARMOR}" ]]; then
    sed -i.bak "s/^    - no-new-privileges:true\$/&\n    - apparmor=${APPARMOR}/" "${f}" && rm -f "${f}.bak"
    grep -q "apparmor=${APPARMOR}" "${f}" || { echo "integration: could not set the AppArmor profile" >&2; return 1; }
  fi
  grep -q 'nofile: {soft: 200000' "${f}" || { echo "integration: could not set the HAProxy file limit" >&2; return 1; }
}

# ---------------------------------------------------------------------------------------------
# preflight: the self-test of scripts/preflight (preflight.sh and gate.sh), including the gate in
# front of the distributed stack. Containers are named ${P}-pf-*.
# ---------------------------------------------------------------------------------------------
run_preflight() {
  compose_tree 45 scripts/preflight
  patch_distributed
  mkdir -p "${work}/pf"
  export PREFLIGHT_TEST_DIR="${work}/pf" PREFLIGHT_TEST_PREFIX="${P}-pf" PREFLIGHT_TEST_GATE=1
  export PREFLIGHT_TEST_GATE_PORT="${PREFLIGHT_TEST_GATE_PORT:-18210}"
  [[ -z "${APPARMOR}" ]] || export PREFLIGHT_TEST_APPARMOR="${APPARMOR}"
  diag() { docker ps -a --filter "name=^${P}-pf" --format '{{.Names}} {{.Status}}'; }
  down() { remove_by_prefix "${P}-pf"; }
  step "preflight self-test (scripts/preflight/tests/run.sh)"
  bash "${work}/tree/scripts/preflight/tests/run.sh"
}
