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

# ---------------------------------------------------------------------------------------------
# consumer: unit tests of the init policy check, then init.py against a real single-node stack
# (scripts/consumer/init-tests.sh): three runs, convergence from a wider policy, refusal of a
# public bucket policy, a passing run again.
# ---------------------------------------------------------------------------------------------
run_consumer() {
  local initdir
  # The busybox image integration.sh uses to remove files that containers own.
  local busybox='busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
  step "init unit tests (policycheck)"
  initdir="${root}/deploy/consumer/init"
  [[ -f "${initdir}/test_policycheck.py" ]] || { echo "integration: ${initdir}/test_policycheck.py is missing" >&2; return 1; }
  # The test file imports policycheck from its own directory; -I drops the working directory from
  # the module path, so the path is given explicitly in the one-line runner.
  (cd "${initdir}" && python3 -B -c 'import sys, unittest; sys.dont_write_bytecode = True; sys.path.insert(0, "."); unittest.main(module="test_policycheck", argv=["unittest", "-v"])')

  copy_tree deploy/consumer scripts/consumer
  ccompose="${work}/tree/deploy/consumer"
  secrets="${work}/consumer-secrets"
  cproj="${P}-consumer"
  cnet="${P}-consumer-net"
  CONSUMER_PROJECT="${cproj}" CONSUMER_NETWORK="${cnet}"
  export CONSUMER_PROJECT CONSUMER_NETWORK
  export CONSUMER_SECRETS_DIR="${secrets}" CONSUMER_BUCKET=app-data
  cargs="-f compose.single.yaml"
  if [[ -n "${APPARMOR}" ]]; then
    export CONSUMER_APPARMOR_PROFILE="${APPARMOR}"
    cargs="${cargs} -f compose.single.apparmor.yaml"
  fi
  if [[ -n "${NET_PREFIX}" ]]; then
    export CONSUMER_SUBNET="${NET_PREFIX}.46.0/24"
    cargs="${cargs} -f compose.subnet.yaml"
  fi
  export CONSUMER_COMPOSE_ARGS="${cargs}"
  # shellcheck disable=SC2206  # word splitting of the -f list is intended
  dcargs=(${cargs})
  diag() { (cd "${ccompose}" && docker compose "${dcargs[@]}" ps -a && docker compose "${dcargs[@]}" logs --no-color --tail 30); }
  down() {
    (cd "${ccompose}" && docker compose "${dcargs[@]}" down -v --remove-orphans)
    remove_by_prefix "${cproj}"
  }
  step "generate secrets"
  "${work}/tree/scripts/consumer/gen-secrets.sh" "${secrets}" >/dev/null
  # The container user is 10001. As root gen-secrets hands the files over itself; otherwise a
  # throwaway container does it, so no sudo is needed on a runner.
  if [[ "$(id -u)" -ne 0 ]]; then
    docker run --rm --user 0:0 -v "${secrets}:/s" --entrypoint sh "${busybox}" -c 'chown -R 10001:10001 /s'
  fi
  step "pull the images and start the single node"
  (cd "${ccompose}" && docker compose "${dcargs[@]}" pull --quiet)
  # CONSUMER_PYTHON_IMAGE is the one the compose file uses; the test tools run it with --pull never.
  (cd "${ccompose}" && docker compose "${dcargs[@]}" up -d --wait --wait-timeout 300 rustfs)
  echo "node healthy after $(( $(date +%s) - start ))s"
  step "init tests against the running node (scripts/consumer/init-tests.sh)"
  "${work}/tree/scripts/consumer/init-tests.sh" "${ccompose}" "${secrets}" "${cnet}" http://rustfs:9000 app-data
}
