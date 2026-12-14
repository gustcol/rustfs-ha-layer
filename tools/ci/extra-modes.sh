#!/usr/bin/env bash
# Integration modes for components that only had compose-config checks: preflight, consumer
# profile, two-site, external KMS, HSM seal and the three-node KMS. Sourced by integration.sh,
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
    # Every service, HAProxy included: where the stock profile blocks unix sockets, HAProxy cannot
    # create its master-worker socketpair either. Keep each service's own indentation.
    sed -i.bak "s/^\( *\)- no-new-privileges:true\$/&\n\1- apparmor=${APPARMOR}/" "${f}" && rm -f "${f}.bak"
    [[ "$(grep -c "apparmor=${APPARMOR}" "${f}")" -ge 2 ]] || { echo "integration: could not set the AppArmor profile" >&2; return 1; }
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
  # The base stack reads the IAM master key from a file and refuses to start without it.
  (umask 027; openssl rand -hex 32 >"${work}/tree/deploy/compose/.iam-master-key")
  RUSTFS_IAM_KEY_GID="$(id -g)"
  export RUSTFS_IAM_KEY_GID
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
  (cd "${initdir}" && python3 -B -m unittest -v test_policycheck)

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

# ---------------------------------------------------------------------------------------------
# twosite: both sites of deploy/two-site on this one host, driven by the profile's own deploy.sh
# and t1_setup.sh. The scripts reach the two "servers" with ssh; tools/ci/twosite-ssh stands in
# for ssh and runs the command locally with a separate HOME per server. Site A binds 127.0.0.1,
# site B 127.0.0.2, both on the same port. The test: certificates, both sites up with TLS, IAM
# user, replication target and rule on A, the target check, one object written on A that must
# arrive on B. Names carry ${P}-twosite instead of rustfsha-twosite so a run never touches a
# stack someone else runs on the same host.
# ---------------------------------------------------------------------------------------------
run_twosite() {
  local gw sub f
  ts="${work}/tree/deploy/two-site"
  copy_tree deploy/two-site
  # Own names in the copy (containers, volumes, network, compose project).
  grep -rIl 'rustfsha-twosite' "${ts}" | while read -r f; do sed -i.bak "s/rustfsha-twosite/${P}-twosite/g" "${f}" && rm -f "${f}.bak"; done
  mkdir -p "${work}/shim" "${work}/fake-ssh"
  cp "${here}/twosite-ssh" "${work}/shim/ssh"
  chmod +x "${work}/shim/ssh"
  export PATH="${work}/shim:${PATH}" DOCKER_CONFIG="${DOCKER_CONFIG:-${HOME}/.docker}"
  export TWOSITE_FAKE_ROOT="${work}/fake-ssh"
  if [[ -n "${NET_PREFIX}" ]]; then sub="${NET_PREFIX}.47.0/24" gw="${NET_PREFIX}.47.1"; else sub="172.30.200.0/24" gw="172.30.200.1"; fi
  export RELAY_SUBNET="${sub}" RELAY_GW="${gw}"
  export HOST_A=a HOST_B=b LAN_IP_A=127.0.0.1 LAN_IP_B=127.0.0.2 REMOTE_DIR=twosite
  export S3_PORT="${TWOSITE_S3_PORT:-39400}" RELAY_PORT_A="${TWOSITE_RELAY_PORT_A:-39421}" RELAY_PORT_B="${TWOSITE_RELAY_PORT_B:-39422}"
  export TLS_LOCAL="${work}/tls" RESULTS_LOCAL="${work}/results"
  export HELPER_IMAGE=alpine:3.23
  if [[ -n "${APPARMOR}" ]]; then export EXTRA_SECURITY_OPT_A="apparmor=${APPARMOR}" EXTRA_SECURITY_OPT_B="apparmor=${APPARMOR}"; fi
  diag() {
    docker ps -a --filter "name=^${P}-twosite" --format '{{.Names}} {{.Status}}'
    for f in a b; do docker logs --tail 20 "${P}-twosite-${f}" 2>&1 | sed "s/^/${f}: /"; done
    tail -n 20 "${work}/results/run.log" 2>/dev/null
  }
  down() { "${ts}/scripts/deploy.sh" down; remove_by_prefix "${P}-twosite"; }
  step "pull the images"
  docker pull -q "${RUSTFS_IMAGE:-rustfs/rustfs:1.0.7}" >/dev/null
  docker pull -q "${HELPER_IMAGE}" >/dev/null
  step "two sites up (deploy.sh up)"
  "${ts}/scripts/deploy.sh" up
  echo "both sites up after $(( $(date +%s) - start ))s"
  step "replication A to B (t1_setup.sh a2b)"
  "${ts}/scripts/t1_setup.sh" a2b
}

# ---------------------------------------------------------------------------------------------
# extkms: RustFS with the AWS KMS backend (RUSTFS_KMS_BACKEND=aws) against the moto emulator, no
# cloud account (scripts/pq/aws-kms-emulator.sh): SSE-S3 round trip, KMS calls reach the emulator,
# an unread object fails closed with the emulator stopped.
# extkms-full: the full batteries of scripts/pq/external-kms, weekly and on request
# (.github/workflows/kms-batteries.yml). EXTKMS_SCRIPTS names the scripts to run (default
# aws-native, 17 checks: outage, rotation, disabled key, revoked and wrong credential). The
# external-bao battery observes token renewal for 300 s and is left out, see tools/ci/README.md.
# ---------------------------------------------------------------------------------------------
run_extkms() {
  local s f
  copy_tree deploy/encryption scripts/pq
  grep -rIl -e 'rustfsha-extkms' -e 'rustfsha-enc-awskms' "${work}/tree" | while read -r f; do
    sed -i.bak -e "s/rustfsha-extkms/${P}-extkms/g" -e "s/rustfsha-enc-awskms/${P}-enc-awskms/g" "${f}" && rm -f "${f}.bak"
  done
  export EXTKMS_RUNDIR="${work}/extkms-run"
  diag() { docker ps -a --filter "name=^${P}-extkms" --filter "name=^${P}-enc-awskms" --format '{{.Names}} {{.Status}}'; }
  down() { remove_by_prefix "${P}-extkms"; remove_by_prefix "${P}-enc-awskms"; }
  if [[ "${mode}" == extkms ]]; then
    [[ -z "${APPARMOR}" ]] || export ENC_APPARMOR_PROFILE="${APPARMOR}"
    step "AWS KMS backend against the emulator (aws-kms-emulator.sh)"
    bash "${work}/tree/scripts/pq/aws-kms-emulator.sh"
    return
  fi
  # The compose file puts the RustFS container under this profile. Without a named project profile
  # the stock Docker profile applies, which is what a GitHub runner has.
  export XK_APPARMOR_PROFILE="${APPARMOR:-docker-default}"
  for s in ${EXTKMS_SCRIPTS:-aws-native}; do
    step "external KMS battery: ${s}"
    bash "${work}/tree/scripts/pq/external-kms/${s}.sh"
  done
}

# ---------------------------------------------------------------------------------------------
# hsm: OpenBao sealed by a PKCS#11 token (SoftHSM2 in a container), scripts/pq/hsm-seal.sh:
# self-unseal while the token is present, data survives a restart, no unseal with the token
# missing or the PIN wrong. SoftHSM2 keeps keys in files, so this tests the seal mechanics and
# the plugin wiring, not an HSM. A hardware token or the YubiHSM needs a device and cannot run here.
# ---------------------------------------------------------------------------------------------
run_hsm() {
  local enc rc=0
  copy_tree deploy/encryption scripts/pq
  enc="${work}/tree/deploy/encryption"
  rm -rf "${enc}/certs" "${enc}/secrets" "${enc}/.env" "${enc}/.stack-state"
  [[ -z "${APPARMOR}" ]] || export ENC_APPARMOR_PROFILE="${APPARMOR}"
  diag() { docker ps -a --filter "name=^${P}-enc" --format '{{.Names}} {{.Status}}'; }
  down() { remove_by_prefix "${P}-enc"; }
  # hsm-seal.sh runs a plain chgrp on the PIN files, which a runner that is not root cannot do to
  # the default secret group; such a runner uses its own group, in the environment and in .env.
  if [[ "$(id -u)" -ne 0 ]]; then ENC_SECRET_GID="$(id -g)"; export ENC_SECRET_GID; fi
  step "generate certificates and secrets"
  "${enc}/stack.sh" init >/dev/null
  sed -i.bak "s/^ENC_PROJECT_BASE=.*/ENC_PROJECT_BASE=${P}-enc/" "${enc}/.env" && rm -f "${enc}/.env.bak"
  if [[ -n "${ENC_SECRET_GID:-}" ]]; then sed -i.bak "s/^ENC_SECRET_GID=.*/ENC_SECRET_GID=${ENC_SECRET_GID}/" "${enc}/.env" && rm -f "${enc}/.env.bak"; fi
  step "SoftHSM2-sealed OpenBao (hsm-seal.sh)"
  "${work}/tree/scripts/pq/hsm-seal.sh" || rc=$?
  return "${rc}"
}

# ---------------------------------------------------------------------------------------------
# kmsha: the encryption stack with the three-node OpenBao (ENC_KMS_HA=1: raft, Transit
# auto-unseal from a separate instance, load balancer): the encrypted round trip of the
# encryption job, then scripts/pq/kms-ha.sh with the leader kill (failover, rejoin) under load.
# ---------------------------------------------------------------------------------------------
run_kmsha() {
  export ENC_KMS_HA=1
  run_encryption
  step "KMS leader failover under load (kms-ha.sh)"
  local scenarios
  read -r -a scenarios <<<"${KMSHA_SCENARIOS:-baseline leader}"
  KMS_HA_MAX_GAP="${KMS_HA_MAX_GAP:-60}" "${work}/tree/scripts/pq/kms-ha.sh" "${scenarios[@]}"
}

# ---------------------------------------------------------------------------------------------
# kubernetes: the Helm chart on a kind cluster (tools/ci/k8s-kind.sh). kind, kubectl and helm must
# be on PATH. The cluster, its kubeconfig and the release are removed by the script itself.
# ---------------------------------------------------------------------------------------------
run_kubernetes() {
  local tool
  for tool in kind kubectl helm; do
    command -v "${tool}" >/dev/null || { echo "integration: ${tool} is not on PATH (tools/ci/install-kind.sh installs kind and kubectl)" >&2; return 1; }
  done
  export K8S_CLUSTER="${P}-k8s"
  "${here}/k8s-kind.sh"
}
