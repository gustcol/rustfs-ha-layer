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
  "encryption-hsm-plugin|deploy/encryption/hsm|docker-compose.hsm.yml docker-compose.hsm-plugin.yml|env_hsm"
  "encryption-hsm-apparmor|deploy/encryption/hsm|docker-compose.hsm.yml docker-compose.hsm-apparmor.yml|env_hsm_apparmor"
  "encryption-hsm-yubihsm|deploy/encryption/hsm/yubihsm|docker-compose.yml|env_yubihsm"
  "consumer-single|deploy/consumer|compose.single.yaml|env_consumer"
  "consumer-single-tls|deploy/consumer|compose.single.yaml compose.single.tls.yaml|env_consumer"
  "consumer-single-apparmor|deploy/consumer|compose.single.yaml compose.single.apparmor.yaml|env_consumer"
  "consumer-single-capped|deploy/consumer|compose.single.yaml compose.single.capped.yaml|env_consumer"
  "consumer-single-monitor|deploy/consumer|compose.single.yaml compose.monitor.yaml|env_consumer"
  "consumer-single-subnet|deploy/consumer|compose.single.yaml compose.subnet.yaml|env_consumer"
  "consumer-cluster|deploy/consumer|compose.cluster.yaml|env_consumer"
  "consumer-cluster-tls|deploy/consumer|compose.cluster.yaml compose.cluster.tls.yaml|env_consumer"
  "consumer-cluster-apparmor|deploy/consumer|compose.cluster.yaml compose.cluster.apparmor.yaml|env_consumer"
  "consumer-cluster-subnet|deploy/consumer|compose.cluster.yaml compose.subnet.yaml|env_consumer"
  "extkms-aws-seal|deploy/encryption/external-kms|common/docker-compose.rustfs.yml common/docker-compose.openbao.yml aws/docker-compose.seal.yml|env_extkms"
  "extkms-aws-seal-plugins|deploy/encryption/external-kms|common/docker-compose.rustfs.yml common/docker-compose.openbao.yml common/docker-compose.plugins.yml aws/docker-compose.seal.yml|env_extkms"
  "extkms-aws-seal-real|deploy/encryption/external-kms|common/docker-compose.rustfs.yml common/docker-compose.openbao.yml aws/docker-compose.seal.real.yml|env_extkms"
  "extkms-aws-native|deploy/encryption/external-kms|common/docker-compose.rustfs.yml aws/docker-compose.native.yml|env_extkms"
  "extkms-aws-native-real|deploy/encryption/external-kms|common/docker-compose.rustfs.yml aws/docker-compose.native.real.yml|env_extkms"
  "extkms-azure-seal|deploy/encryption/external-kms|common/docker-compose.rustfs.yml common/docker-compose.openbao.yml azure/docker-compose.seal.yml|env_extkms"
  "extkms-azure-seal-real|deploy/encryption/external-kms|common/docker-compose.rustfs.yml common/docker-compose.openbao.yml azure/docker-compose.seal.real.yml|env_extkms"
  "extkms-gcp-seal|deploy/encryption/external-kms|common/docker-compose.rustfs.yml common/docker-compose.openbao.yml gcp/docker-compose.seal.yml|env_extkms"
  "extkms-gcp-seal-real|deploy/encryption/external-kms|common/docker-compose.rustfs.yml common/docker-compose.openbao.yml gcp/docker-compose.seal.real.yml|env_extkms"
  "extkms-external-bao-server|deploy/encryption/external-kms|external-bao/docker-compose.server.yml|env_extkms"
  "extkms-external-bao-approle|deploy/encryption/external-kms|common/docker-compose.rustfs.yml external-bao/docker-compose.client-approle.yml|env_extkms"
  "extkms-external-bao-tokenfile|deploy/encryption/external-kms|common/docker-compose.rustfs.yml external-bao/docker-compose.client-tokenfile.yml|env_extkms"
  "encryption-distributed-kmsha|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao-ha.yml|env_encryption_kmsha"
  "encryption-distributed-apparmor|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml docker-compose.apparmor.distributed.yml docker-compose.apparmor.kms.yml|env_encryption_apparmor"
  "encryption-readonly-apparmor-kmsha|deploy/encryption|docker-compose.readonly.yml docker-compose.openbao-ha.yml docker-compose.apparmor.readonly.yml docker-compose.apparmor.kmsha.yml|env_encryption_apparmor_kmsha"
  "encryption-distributed-obs|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml docker-compose.obs.yml docker-compose.obs.distributed.yml docker-compose.debug-ports.yml|env_encryption"
  "encryption-readonly-obs-apparmor|deploy/encryption|docker-compose.readonly.yml docker-compose.openbao.yml docker-compose.obs.yml docker-compose.obs.readonly.yml docker-compose.apparmor.readonly.yml docker-compose.apparmor.kms.yml docker-compose.apparmor.obs.yml|env_encryption_apparmor"
  "observability|deploy/observability/compose|docker-compose.yml|env_observability"
  "observability-expose|deploy/observability/compose|docker-compose.yml docker-compose.expose.yml|env_observability"
  "observability-cluster|deploy/observability/compose-cluster|docker-compose.yml|env_observability_cluster"
  "observability-cluster-expose|deploy/observability/compose-cluster|docker-compose.yml docker-compose.expose.yml|env_observability_cluster"
  "preflight-node-exporter|deploy/observability/preflight|node-exporter.compose.yml|env_preflight"
  "hardening-distributed|deploy/compose|distributed.yaml ../hardening/docker-compose.hardening.distributed.yaml|env_hardening"
  "hardening-distributed-apparmor|deploy/compose|distributed.yaml ../hardening/docker-compose.hardening.distributed.yaml ../hardening/docker-compose.hardening.apparmor.distributed.yaml|env_hardening_apparmor"
  "baseline-apparmor|deploy/compose|distributed.yaml ../hardening/docker-compose.baseline.apparmor.yaml|env_hardening_apparmor"
  "baseline-root|deploy/compose|distributed.yaml ../hardening/docker-compose.baseline.root.yaml|env_base"
  "hardening-encryption|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml ../hardening/encryption/docker-compose.hardening.distributed.yml|env_encryption"
  "mitigated|deploy/mitigations|docker-compose.mitigated.yaml|env_mitigations"
  "mitigated-apparmor-subnet|deploy/mitigations|docker-compose.mitigated.yaml compose.apparmor.yaml compose.subnet.yaml compose.small-disk.yaml|env_mitigations"
  "mitigated-baseline|deploy/mitigations|docker-compose.mitigated.yaml tests/compose.baseline.yaml|env_mitigations"
  "hardening-encryption-obs|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml docker-compose.obs.yml docker-compose.obs.distributed.yml ../hardening/encryption/docker-compose.hardening.distributed.yml ../hardening/encryption/docker-compose.hardening.monitoring.yml|env_encryption"
  "mitigated-encrypted|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml ../mitigations/docker-compose.encrypted.yaml|env_encryption_mitigated"
  "mitigated-encrypted-obs|deploy/encryption|docker-compose.distributed.yml docker-compose.openbao.yml docker-compose.obs.yml docker-compose.obs.distributed.yml ../mitigations/docker-compose.encrypted.yaml ../mitigations/docker-compose.encrypted.obs.yaml|env_encryption_mitigated"
  "two-site-a|deploy/two-site|compose.site-a.yml|env_twosite"
  "two-site-b|deploy/two-site|compose.site-b.yml|env_twosite"
  "two-site-a-kms|deploy/two-site|compose.site-a.yml compose.kms-a.yml|env_twosite"
  "two-site-b-kms|deploy/two-site|compose.site-b.yml compose.kms-b.yml|env_twosite"
)

# Compose files that cannot be checked here, with the reason. They still have to be listed.
UNCHECKED=(
  "deploy/hardening/docker-compose.hardening.single.yaml|overrides upstream's root docker-compose-simple.yml, not carried here"
  "deploy/hardening/docker-compose.hardening.apparmor.single.yaml|overrides upstream's root docker-compose-simple.yml, not carried here"
  "deploy/hardening/encryption/docker-compose.hardening.monitoring-grafana.yml|goes with the monitoring glue file that encryption-test.sh --monitoring-glue adds, not with the stack's own docker-compose.obs.yml"
)

# Dummy values. They only have to satisfy interpolation; nothing is started with them.
env_base() {
  export RUSTFS_ACCESS_KEY=ci-access-key RUSTFS_SECRET_KEY=ci-secret-value HAPROXY_STATS_PASSWORD=ci-stats-value RUSTFS_IAM_KEY_GID=1000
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

# The textfile directory the preflight writes its results into.
env_preflight() {
  export PREFLIGHT_TEXTFILE_DIR=/var/lib/rustfs-preflight/textfile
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
  # Derived in stack.sh from the per-topology .env values that "init" writes. 198.18.0.0/24 is a
  # benchmark range; the checks only render the files, they create no network.
  export ENC_SUBNET=198.18.0.0/24 ENC_LB_IP=198.18.0.250 ENC_SUFFIX=ci
  export ENC_SECRET_GID="${ENC_SECRET_GID:-10443}" ENC_KMS_WRITER_ROLE_ID=ci-writer ENC_KMS_READER_ROLE_ID=ci-reader
  export ENC_MON_SUBNET=198.18.1.0/24 ENC_MON_IP=198.18.1.250 ENC_OTLP_SUBNET=198.18.2.0/24 ENC_OTLP_IP=198.18.2.250
  export ENC_SERVER_CURVES="X25519MLKEM768:X25519:P-256" ENC_SERVER_MIN_TLS=TLSv1.2
  if [[ "${ENC_SCHEME:-https}" == https ]]; then
    export ENC_TLS_PATH=/tls ENC_EDGE_CPORT=8443
  else
    export ENC_TLS_PATH="" ENC_EDGE_CPORT=8080
  fi
}

# The mitigations overlay on the encrypted stack: its secret files come from prepare-secrets.sh.
env_encryption_mitigated() {
  env_encryption "$1"
  env_mitigations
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

env_hsm_apparmor() {
  env_hsm "$1"
  export ENC_APPARMOR_PROFILE=rustfs-hardening-default
}

# The YubiHSM harness: run.sh exports these; the device and the relay are not needed for config.
env_yubihsm() {
  export WORK=/nonexistent/yubihsm-work RUN_UID=10001 RUN_GID=10001 BAO_PORT=18277 S3_PORT=18278 \
    RELAY_PORT=12346 RELAY_BIND=198.18.77.1 HSM_SUBNET=198.18.77.0/24 COMPOSE_PROFILES=rustfs,relay
}

# The external-KMS profiles: scripts/pq/external-kms/lib.sh writes these to a compose.env per run.
env_extkms() {
  env_base
  export COMPOSE_PROJECT_NAME=extkms-ci XK_EXT_DIR="$1" XK_STATE="${XK_STATE_CI:-/nonexistent/extkms-state}" \
    RUSTFS_IMAGE="rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c" \
    XK_KMS_KEY=rustfs-ci XK_SUBNET=198.18.47.0/24 XK_EXTNET=extkms-ci-net XK_APPARMOR_PROFILE=rustfs-hardening-default \
    OPENBAO_IMAGE="openbao/openbao:2.6.6@sha256:91f37e006ca5a1ea274b146c5406e2abfb67e5338267ce56c0874285879d9e2d" \
    MOTO_IMAGE=motoserver/moto@sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219 \
    LOWKEY_IMAGE=nagyesta/lowkey-vault:7.3.37-ubi10-minimal \
    XK_AWS_ENDPOINT=https://kms.example.invalid XK_AWS_INSECURE=false XK_AWS_KEY_ID=ci-key XK_AWS_REGION=eu-west-1 \
    XK_AZ_CLIENT_ID=ci-client XK_AZ_IDENTITY_ENDPOINT=https://identity.example.invalid XK_AZ_KEY_NAME=ci-key \
    XK_AZ_LOWKEY_ARGS='' XK_AZ_P12_PASS=ci-p12-value XK_AZ_RESOURCE=https://vault.example.invalid XK_AZ_TENANT_ID=ci-tenant \
    XK_AZ_VAULT_NAME=ci-vault XK_GCP_CRYPTO_KEY=ci-key XK_GCP_KEY_RING=ci-ring XK_GCP_PROJECT=ci-project \
    XK_GCP_REGION=europe-west4 XK_ROLE_ID=ci-role XK_VAULT_ADDRESS=https://bao.example.invalid:8200 XK_VAULT_NAMESPACE=''
}

# The consumer profile: gen-secrets.sh and gen-tls.sh write these directories; config does not
# read the files.
env_consumer() {
  export CONSUMER_SECRETS_DIR="${CONSUMER_SECRETS_DIR_CI:-/nonexistent/consumer-secrets}" \
    CONSUMER_TLS_DIR="${CONSUMER_TLS_DIR_CI:-/nonexistent/consumer-tls}" CONSUMER_DATA_VOLUME=consumer-ci-data \
    CONSUMER_SUBNET=198.18.48.0/24 CONSUMER_APPARMOR_PROFILE=rustfs-hardening-default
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
  : >"${TWOSITE_HOME}/creds/a-kms.bao.env"
  : >"${TWOSITE_HOME}/creds/b-kms.bao.env"
  export TWOSITE_HOME SITE_BIND_IP=192.0.2.10
}

# The mitigated stack takes its credentials from files; config does not read them.
# HAProxy reads metrics_auth when it parses the config, so the checks need throwaway files.
env_mitigations() {
  local dir
  dir="$(mktemp -d)"
  "${root:?}/deploy/mitigations/scripts/prepare-secrets.sh" "${dir}" --owner "$(id -u):$(id -g)" >/dev/null
  chmod a+rx "${dir}" && chmod a+r "${dir}"/*
  export MITIG_SECRETS_DIR="${dir}" MITIG_SUBNET=198.51.100.0/28 MITIG_BACKEND_SUBNET=198.51.100.16/28 MITIG_BACKEND_RANGE=198.51.100.24/29 MITIG_HAPROXY_IP=198.51.100.18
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
