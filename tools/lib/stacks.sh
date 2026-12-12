# shellcheck shell=bash
# Compose stacks known to the checks. Sourced by check-compose.sh and check-haproxy.sh.
#
# One entry per stack: id|directory|compose files|env setup function
# Every compose file under deploy/ must belong to a stack, so a newly imported stack fails
# the checks until it is added here.

STACKS=(
  "distributed|deploy/compose|distributed.yaml|env_base"
  "readonly|deploy/compose|readonly.yaml|env_base"
  "cached|deploy/compose|cached.yaml|env_base"
  "moka-cache|deploy/compose|moka-cache.yaml|env_base"
  "encryption-distributed|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml|env_encryption"
  "encryption-readonly|deploy/encryption|docker-compose.readonly.yml docker-compose.openbao.yml|env_encryption"
  "encryption-hsm|deploy/encryption/hsm|docker-compose.hsm.yml|env_hsm"
  "encryption-distributed-kmsha|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao-ha.yml|env_encryption_kmsha"
  "encryption-distributed-apparmor|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml docker-compose.apparmor.distributed.yml docker-compose.apparmor.kms.yml|env_encryption_apparmor"
  "encryption-readonly-apparmor-kmsha|deploy/encryption|docker-compose.readonly.yml docker-compose.openbao-ha.yml docker-compose.apparmor.readonly.yml docker-compose.apparmor.kmsha.yml|env_encryption_apparmor_kmsha"
  "observability|deploy/observability/compose|docker-compose.yml|env_observability"
  "observability-expose|deploy/observability/compose|docker-compose.yml docker-compose.expose.yml|env_observability"
  "observability-cluster|deploy/observability/compose-cluster|docker-compose.yml|env_observability_cluster"
  "observability-cluster-expose|deploy/observability/compose-cluster|docker-compose.yml docker-compose.expose.yml|env_observability_cluster"
  "hardening-distributed|deploy/compose|distributed.yaml ../hardening/docker-compose.hardening.distributed.yaml|env_hardening"
  "hardening-distributed-apparmor|deploy/compose|distributed.yaml ../hardening/docker-compose.hardening.distributed.yaml ../hardening/docker-compose.hardening.apparmor.distributed.yaml|env_hardening_apparmor"
  "baseline-apparmor|deploy/compose|distributed.yaml ../hardening/docker-compose.baseline.apparmor.yaml|env_hardening_apparmor"
  "baseline-root|deploy/compose|distributed.yaml ../hardening/docker-compose.baseline.root.yaml|env_base"
  "hardening-encryption|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml ../hardening/encryption/docker-compose.hardening.distributed.yml|env_encryption"
  "two-site-a|deploy/two-site|compose.site-a.yml|env_twosite"
  "two-site-b|deploy/two-site|compose.site-b.yml|env_twosite"
)

# Compose files that cannot be checked here, with the reason. They still have to be listed.
UNCHECKED=(
  "deploy/hardening/docker-compose.hardening.single.yaml|overrides upstream's root docker-compose-simple.yml, not carried here"
  "deploy/hardening/docker-compose.hardening.apparmor.single.yaml|overrides upstream's root docker-compose-simple.yml, not carried here"
)

# Dummy values. They only have to satisfy interpolation; nothing is started with them.
env_base() {
  export RUSTFS_ACCESS_KEY=ci-access-key RUSTFS_SECRET_KEY=ci-secret-value HAPROXY_STATS_PASSWORD=ci-stats-value
}

env_observability() {
  env_base
  export GRAFANA_ADMIN_PASSWORD=ci-grafana-value
}

# The four-node stack reads these from the .env that prepare.sh writes.
env_observability_cluster() {
  env_base
  export KMS_LOCAL_MASTER_KEY=ci-kms-master-value
}

# Mirrors what deploy/encryption/stack.sh exports before it calls docker compose.
env_encryption() {
  local dir="$1"
  set -a
  # shellcheck disable=SC1091
  . "${dir}/.env.example"
  set +a
  export HAPROXY_STATS_PASSWORD=ci-stats-value
  export COMPOSE_PROJECT_NAME=rustfsha-enc-ci COMPOSE_PROFILES=kms
  export ENC_EDGE_PORT=19600 ENC_STATS_PORT=19601 ENC_WRITER_PORT=19602 ENC_BAO_PORT=19603
  export ENC_KMS_ADDRESS=https://openbao:8200 ENC_KMS_ENABLE=true
  if [[ "${ENC_SCHEME:-https}" == https ]]; then
    export ENC_TLS_PATH=/tls ENC_EDGE_CPORT=8443
  else
    export ENC_TLS_PATH="" ENC_EDGE_CPORT=8080
  fi
}

# Three-node OpenBao behind its own HAProxy (ENC_KMS_HA=1 in stack.sh).
env_encryption_kmsha() {
  env_encryption "$1"
  export ENC_KMS_HA=1 COMPOSE_PROFILES=kmsha
}

# Every container under a loaded AppArmor profile (ENC_APPARMOR_PROFILE in stack.sh).
env_encryption_apparmor() {
  env_encryption "$1"
  export ENC_APPARMOR_PROFILE=rustfs-hardening-default
}

env_encryption_apparmor_kmsha() {
  env_encryption_kmsha "$1"
  export ENC_APPARMOR_PROFILE=rustfs-hardening-default
}

# The SoftHSM-sealed OpenBao that scripts/pq/hsm-seal.sh starts in its own project.
env_hsm() {
  env_encryption "$1/.."
  export HSM_PIN_DIR=/nonexistent/hsm-pin
}

# The hardening overrides take their credentials from files; config does not read them.
env_hardening() {
  env_base
  export RUSTFS_SECRETS_DIR=/nonexistent/rustfs-secrets
}

env_hardening_apparmor() {
  env_hardening
  export RUSTFS_APPARMOR_PROFILE=rustfs-hardening-default
}

# Mirrors what deploy/two-site/scripts/server/prepare-site.sh writes: a working directory with
# the credentials file the stack reads. Documentation address, nothing is started.
env_twosite() {
  TWOSITE_HOME="$(mktemp -d)"
  mkdir -p "${TWOSITE_HOME}/creds" "${TWOSITE_HOME}/etc"
  : >"${TWOSITE_HOME}/creds/a-root.compose.env"
  : >"${TWOSITE_HOME}/creds/b-root.compose.env"
  export TWOSITE_HOME SITE_BIND_IP=192.0.2.10
}

# normalize PATH: drop "dir/.." pairs.
normalize() {
  local p="$1"
  while [[ "${p}" =~ (^|/)[^/.][^/]*/\.\./ ]]; do
    p="${p/${BASH_REMATCH[0]}/${BASH_REMATCH[1]}}"
  done
  printf '%s\n' "${p}"
}

# Print every compose file under deploy/ that no stack lists.
unlisted_compose_files() {
  local root="$1" f known=" " entry dir files x
  for entry in "${STACKS[@]}"; do
    IFS='|' read -r _ dir files _ <<<"${entry}"
    for x in ${files}; do known+="$(normalize "${dir}/${x}") "; done
  done
  for entry in "${UNCHECKED[@]}"; do known+="${entry%%|*} "; done
  while IFS= read -r f; do
    grep -q -E '^services:' "${root}/${f}" || continue
    [[ "${known}" == *" ${f} "* ]] || echo "${f}"
  done < <(cd "${root}" && find deploy -type f \( -name '*.yml' -o -name '*.yaml' \) | LC_ALL=C sort)
}
