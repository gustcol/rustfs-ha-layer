#!/usr/bin/env bash
# Integration tests with the official image. Each mode brings a stack up, runs a short round
# trip through it, and tears it down again. The last line of the output is always
#   PASS integration MODE in Ns      or      FAIL integration MODE: step 'NAME' (status N) ...
#
#   tools/ci/integration.sh [MODE]        MODE: distributed (default), quickstart, hardened, encryption, backup, backup-large, kubernetes
#   KEEP=1 tools/ci/integration.sh MODE   leave the stack running
#   tools/ci/run-local.sh MODE|all        the same thing on a Docker host, see tools/ci/README.md
#
#   distributed  4 RustFS nodes behind HAProxy; HAProxy must see all four up; S3 smoke test.
#   quickstart   the commands of the Quick start section of README.md, run as written (ports 8090
#                and 8405 must be free).
#   hardened     the same stack with deploy/hardening applied (non-root, read-only root fs,
#                credentials as files); checks those properties, then the S3 smoke test.
#   encryption   deploy/encryption distributed stack, hybrid PQ TLS at the edge, SSE-S3 with
#                keys from OpenBao Transit; multipart, range and copy round trip on encrypted
#                objects (scripts/pq/s3-roundtrip.sh).
#   backup       a small, self-contained backup drill (tools/ci/backup-ci.sh): full and
#                incremental backup, the delete guard, restore into an empty server, and a
#                download-and-hash check with an independent client (about 150 objects).
#   backup-large the same sequence with 5000 objects and the full-size large objects (OBJECTS=n
#                changes it). Not part of the push checks; see .github/workflows/backup-drill.yml.
#   preflight, consumer, twosite, extkms, extkms-full, hsm, kmsha, kubernetes
#                components that had no integration check (tools/ci/extra-modes.sh); what each
#                one runs is in tools/ci/README.md.
#
# Environment (all optional):
#   CI_PREFIX            prefix of every compose project, container, volume and network (rustfsha-ci)
#   CI_APPARMOR_PROFILE  name of a loaded AppArmor profile for the RustFS containers. Empty on
#                        GitHub runners. Needed on hosts where the stock profile blocks unix sockets.
#   CI_NET_PREFIX        first two octets of a private range (for example 10.251) from which each
#                        stack gets its own /24 network. Needed on hosts whose default Docker
#                        address pools are used up; empty on GitHub runners.
#   CI_FAULT=1           break one check on purpose (encryption, backup): the run must then FAIL
#   KEEP=1               leave the stack running
#
# Scripts that write state (certificates, .env files) run on a temporary copy of the tree.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/../.." && pwd)"
# shellcheck source=lib.sh
. "${here}/lib.sh"
mode="${1:-distributed}"
P="${CI_PREFIX:-rustfsha-ci}"
APPARMOR="${CI_APPARMOR_PROFILE:-}"
NET_PREFIX="${CI_NET_PREFIX:-}"
work="$(mktemp -d)"
CI_STEP_FILE="${work}.step"
export CI_STEP_FILE CI_PREFIX="${P}" CI_APPARMOR_PROFILE="${APPARMOR}"
: >"${CI_STEP_FILE}"
start=$(date +%s)
# The two functions below are redefined by each mode and called from teardown. They run in a
# subshell, so an error in them cannot change the exit status of the job.
# shellcheck disable=SC2329
diag() { :; }   # print what helps to debug a failure (bounded)
# shellcheck disable=SC2329
down() { :; }   # remove everything the mode created

# Everything a mode's diag() and down() use is a global: the EXIT trap runs after the mode
# function returned, and a "local" would be unset there (this made a green run exit 1 once).
teardown() {
  local rc=$? failed_step secs
  set +e
  failed_step="$(cat "${CI_STEP_FILE}" 2>/dev/null)"
  secs=$(( $(date +%s) - start ))
  if [[ "${rc}" -ne 0 ]]; then ( diag ) >&2; fi
  if [[ -z "${KEEP:-}" ]]; then
    ( down ) >/dev/null 2>&1 || echo "warning: cleanup of ${mode} reported errors; check for leftovers named ${P}-*" >&2
    # Containers leave files owned by their own users in bind-mounted directories; remove those
    # through a container when the runner user cannot.
    rm -rf "${work}" 2>/dev/null ||
      docker run --rm -v "${work}:/w" --entrypoint sh busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec -c 'rm -rf /w/* /w/.[!.]*' >/dev/null 2>&1
    rm -rf "${work}" 2>/dev/null
  fi
  rm -f "${CI_STEP_FILE}"
  if [[ "${rc}" -eq 0 ]]; then
    echo "PASS integration ${mode} in ${secs}s"
  else
    echo "FAIL integration ${mode}: step '${failed_step:-setup}' (status ${rc}) after ${secs}s"
  fi
  exit "${rc}"
}
trap teardown EXIT

# Copy the parts of the tree a mode needs into the work directory, keeping their layout.
copy_tree() {
  local p
  for p in "$@"; do
    mkdir -p "${work}/tree/$(dirname "${p}")"
    cp -R "${root}/${p}" "${work}/tree/${p}"
  done
}

# HAProxy stats CSV through curl, the password on stdin rather than on the command line.
servers_up() { # servers_up PORT BACKEND PASSWORD
  printf 'user = "admin:%s"\n' "$3" |
    curl -fsS -K - "http://127.0.0.1:$1/stats;csv" |
    awk -F, -v b="$2" '$1==b && $2 ~ /^node/ && $18=="UP"' | wc -l | tr -d ' '
}

wait_servers() { # wait_servers PORT BACKEND PASSWORD COUNT
  local up=0
  for _ in $(seq 1 60); do
    up="$(servers_up "$1" "$2" "$3")" || up=0
    [[ "${up}" == "$4" ]] && break
    sleep 2
  done
  echo "HAProxy servers up: ${up}/$4"
  [[ "${up}" == "$4" ]]
}

# ipam_yaml N: a compose "networks.default" block with the /24 CI_NET_PREFIX.N.0, or nothing.
ipam_block() { # ipam_block INDENT SUBNET_INDEX
  printf '%sipam:\n%s  config:\n%s    - subnet: %s.%s.0/24\n' "$1" "$1" "$1" "${NET_PREFIX}" "$2"
}

# AppArmor override for HAProxy and the RustFS nodes of deploy/compose/distributed.yaml, when a profile is set.
apparmor_override() {
  local f="${work}/apparmor.yaml" n
  {
    echo "services:"
    for n in haproxy node0 node1 node2 node3; do printf '  %s:\n    security_opt:\n      - apparmor=%s\n' "${n}" "${APPARMOR}"; done
  } >"${f}"
  printf '%s' "${f}"
}

# Copy of the compose files the plain stacks use, with a network of its own when CI_NET_PREFIX is set.
compose_tree() { # compose_tree SUBNET_INDEX paths...
  local idx="$1" f="${work}/tree/deploy/compose/distributed.yaml"
  shift
  copy_tree deploy/compose deploy/haproxy "$@"
  # distributed.yaml takes its subnet and the HAProxy address from the environment, so set those
  # instead of adding a second ipam block.
  if [[ -n "${NET_PREFIX}" ]]; then
    grep -q 'RUSTFS_NET_SUBNET' "${f}" || { echo "integration: ${f} has no RUSTFS_NET_SUBNET" >&2; return 1; }
    export RUSTFS_NET_SUBNET="${NET_PREFIX}.${idx}.0/24" RUSTFS_PROXY_IP="${NET_PREFIX}.${idx}.250"
  fi
}

run_distributed() {
  compose_tree 41
  cd "${work}/tree/deploy/compose"
  export RUSTFS_PROJECT_NAME="${RUSTFS_PROJECT_NAME:-${P}-dist}"
  export RUSTFS_PROXY_PORT="${RUSTFS_PROXY_PORT:-18090}" HAPROXY_STATS_PORT="${HAPROXY_STATS_PORT:-18405}"
  RUSTFS_ACCESS_KEY="$(openssl rand -hex 12)"
  RUSTFS_SECRET_KEY="$(openssl rand -hex 24)"
  HAPROXY_STATS_PASSWORD="$(openssl rand -hex 16)"
  export RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY HAPROXY_STATS_PASSWORD
  # The stack reads the IAM master key from a file and refuses to start without it.
  (umask 027; openssl rand -hex 32 >"${work}/iam-master-key")
  RUSTFS_IAM_MASTER_KEY_FILE="${work}/iam-master-key" RUSTFS_IAM_KEY_GID="$(id -g)"
  export RUSTFS_IAM_MASTER_KEY_FILE RUSTFS_IAM_KEY_GID
  dcfiles=(-f distributed.yaml)
  [[ -z "${APPARMOR}" ]] || dcfiles+=(-f "$(apparmor_override)")
  dc() { docker compose "${dcfiles[@]}" "$@"; }
  diag() { dc ps -a; dc logs --no-color --tail 30; }
  down() { dc down -v --remove-orphans; }
  step "bring the stack up"
  dc up -d --wait --wait-timeout 420
  echo "stack healthy after $(( $(date +%s) - start ))s"
  step "HAProxy sees all four nodes"
  wait_servers "${HAPROXY_STATS_PORT}" rustfs_distributed "${HAPROXY_STATS_PASSWORD}" 4
  step "S3 smoke test"
  ENDPOINT="http://127.0.0.1:${RUSTFS_PROXY_PORT}" "${here}/s3-smoke.sh"
}

# The quick start of the top README, as written, on a copy of the tree.
run_quickstart() {
  compose_tree 47
  cp "${root}/README.md" "${work}/tree/README.md"
  export RUSTFS_PROJECT_NAME="${RUSTFS_PROJECT_NAME:-${P}-quick}"
  local script="${work}/quickstart.sh"
  "${here}/readme-quickstart.sh" "${work}/tree/README.md" >"${script}"
  # The README names port 8090; a host that uses it can pick another with RUSTFS_PROXY_PORT.
  if [[ -n "${RUSTFS_PROXY_PORT:-}" ]]; then
    sed "s#127.0.0.1:8090#127.0.0.1:${RUSTFS_PROXY_PORT}#" "${script}" >"${script}.port"
    mv "${script}.port" "${script}"
  fi
  # Hosts that need an AppArmor profile get it as one more compose file; nothing else changes.
  if [[ -n "${APPARMOR}" ]]; then
    sed "s#-f distributed.yaml#-f distributed.yaml -f $(apparmor_override)#" "${script}" >"${script}.aa"
    mv "${script}.aa" "${script}"
  fi
  diag() { (cd "${work}/tree/deploy/compose" && docker compose -f distributed.yaml ps -a && docker compose -f distributed.yaml logs --no-color --tail 30); }
  down() { (cd "${work}/tree/deploy/compose" && docker compose -f distributed.yaml down -v --remove-orphans); }
  step "run the README quick start"
  (cd "${work}/tree" && bash -euo pipefail "${script}")
  echo
}

run_hardened() {
  local c user ro
  secrets="${work}/secrets"
  compose_tree 42 deploy/hardening scripts/hardening
  "${work}/tree/scripts/hardening/gen-secrets.sh" "${secrets}" >/dev/null
  if [[ -n "${NET_PREFIX}" ]]; then
    # The hardening override replaces the default network with backend and edge; give both a /24.
    local hf="${work}/tree/deploy/hardening/docker-compose.hardening.distributed.yaml"
    awk -v b="$(ipam_block '    ' 45)" -v e="$(ipam_block '    ' 46)" '
      /^  backend:$/ { print; inb = 1; next }
      inb && /^    internal: true$/ { print; print b; inb = 0; next }
      /^  edge: \{\}$/ { print "  edge:"; print e; next }
      { print }' "${hf}" >"${hf}.new" && mv "${hf}.new" "${hf}"
    if ! { grep -q "subnet: ${NET_PREFIX}.45.0/24" "${hf}" && grep -q "subnet: ${NET_PREFIX}.46.0/24" "${hf}"; }; then
      echo "integration: could not set the networks of the hardened stack" >&2
      return 1
    fi
  fi
  export RUSTFS_SECRETS_DIR="${secrets}" RUSTFS_PROJECT_NAME="${RUSTFS_PROJECT_NAME:-${P}-hard}"
  export RUSTFS_PROXY_PORT="${RUSTFS_PROXY_PORT:-18092}"
  [[ -z "${APPARMOR}" ]] || export RUSTFS_APPARMOR_PROFILE="${APPARMOR}"
  # Some hosts keep all data volumes on one device; the server refuses that unless told.
  export RUSTFS_UNSAFE_BYPASS_DISK_CHECK="${RUSTFS_UNSAFE_BYPASS_DISK_CHECK:-true}"
  dc() { "${work}/tree/scripts/hardening/compose.sh" distributed "$@"; }
  diag() { dc ps -a; dc logs --no-color --tail 30; }
  down() { dc down -v --remove-orphans; }
  step "bring the hardened stack up"
  dc up -d --wait --wait-timeout 420
  echo "hardened stack healthy after $(( $(date +%s) - start ))s"
  step "containers are non-root with a read-only root filesystem"
  for c in $(dc ps -q); do
    read -r user ro < <(docker inspect -f '{{.Config.User}} {{.HostConfig.ReadonlyRootfs}}' "${c}")
    if [[ "${ro}" != true || -z "${user}" || "${user}" == 0 || "${user}" == 0:* || "${user}" == root* ]]; then
      echo "FAIL $(docker inspect -f '{{.Name}}' "${c}"): user '${user}', read-only root ${ro}" >&2
      return 1
    fi
  done
  echo "ok   every running container is non-root with a read-only root filesystem"
  step "credentials are not in any container environment"
  local ids
  mapfile -t ids < <(dc ps -q)
  if grep -q -E '^(RUSTFS_ACCESS_KEY|RUSTFS_SECRET_KEY)=' < <(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${ids[@]}"); then
    echo "FAIL credentials are passed as environment variables" >&2
    return 1
  fi
  echo "ok   credentials are not in any container environment"
  step "S3 smoke test"
  set -a
  # shellcheck disable=SC1091  # written by gen-secrets.sh above
  . "${secrets}/client.env"
  set +a
  RUSTFS_ACCESS_KEY="${S3_ACCESS_KEY}" RUSTFS_SECRET_KEY="${S3_SECRET_KEY}" \
    ENDPOINT="http://127.0.0.1:${RUSTFS_PROXY_PORT}" "${here}/s3-smoke.sh"
}

run_encryption() {
  local rt extra
  copy_tree deploy/encryption scripts/pq
  enc="${work}/tree/deploy/encryption"
  rt="${work}/tree/scripts/pq/s3-roundtrip.sh"
  rm -rf "${enc}/certs" "${enc}/secrets" "${enc}/.env" "${enc}/.stack-state"
  export ENC_SCHEME=https ENC_TLS_MODE=hybrid ENC_SSE=sse-s3 ENC_TOPOLOGY=distributed
  [[ -z "${APPARMOR}" ]] || export ENC_APPARMOR_PROFILE="${APPARMOR}"
  diag() { "${enc}/stack.sh" logs >&2; }
  down() { "${enc}/stack.sh" destroy distributed; }
  step "generate certificates and secrets"
  "${enc}/stack.sh" init >/dev/null
  # Own project names, so a stack someone runs from the source branch on the same Docker host
  # is not reused or torn down.
  sed -i.bak "s/^ENC_PROJECT_BASE=.*/ENC_PROJECT_BASE=${P}-enc/" "${enc}/.env" && rm -f "${enc}/.env.bak"
  extra=""
  if [[ -n "${NET_PREFIX}" ]]; then
    { echo "networks:"; echo "  default:"; ipam_block '    ' 43; } >"${enc}/ci-network.yml"
    extra="${extra} -f ci-network.yml"
  fi
  # shellcheck disable=SC2016  # ${KMS_FILE} is text in stack.sh, not a variable here
  if [[ -n "${extra}" ]]; then
    sed -i.bak "s#-f \"\${KMS_FILE}\")#-f \"\${KMS_FILE}\" ${extra})#" "${enc}/stack.sh" && rm -f "${enc}/stack.sh.bak"
    grep -q ci-network.yml "${enc}/stack.sh" || { echo "integration: could not add the CI network" >&2; return 1; }
  fi
  # The range check pipes "tail | head"; head exits first and tail prints "Broken pipe" for every
  # range check. Same bytes, no noise. Applied only while the imported script still has the old line.
  # shellcheck disable=SC2016  # the pattern is text in s3-roundtrip.sh
  sed -i.bak 's#tail -c +\$((first + 1)) "\${WORK}/full" | head -c \$((last - first + 1))#head -c $((last + 1)) "${WORK}/full" | tail -c $((last - first + 1))#' "${rt}" && rm -f "${rt}.bak"
  if [[ -n "${CI_FAULT:-}" ]]; then
    # Self-test: expect the wrong encryption header. The run must end with FAIL.
    sed -i.bak 's/"SSE-S3: the copy is itself encrypted" AES256/"SSE-S3: the copy is itself encrypted" CI-FAULT-INJECTED/' "${rt}" && rm -f "${rt}.bak"
    grep -q CI-FAULT-INJECTED "${rt}" || { echo "integration: fault injection did not apply" >&2; return 1; }
  fi
  step "bring the encrypted stack up"
  if ! "${enc}/stack.sh" up distributed; then
    [[ "${ENC_KMS_HA:-0}" == 1 ]] || return 1
    # With the three-node KMS the RustFS nodes can start before every peer resolves, and the first
    # "up" then fails (local-host detection). "up" again restarts them together once the KMS is
    # unsealed, which is the documented recovery (deploy/encryption/README.md, KMS restarts).
    echo "first start of the KMS HA stack failed; running stack.sh up again"
    "${enc}/stack.sh" up distributed
  fi
  echo "encrypted stack up after $(( $(date +%s) - start ))s"
  step "encrypted multipart, range and copy round trip"
  "${rt}"
}

run_backup() {
  local cpus
  copy_tree scripts/backup
  bk="${work}/tree/scripts/backup"
  drill="${work}/drill"
  # Own names for the compose project, containers, volumes and network: the drill scripts fix
  # them to "rustfsha-backup", which would clash with a drill someone runs on the same host.
  grep -rl 'rustfsha-backup' "${bk}" | while read -r f; do sed -i.bak "s/rustfsha-backup/${P}-backup/g" "${f}" && rm -f "${f}.bak"; done
  # Docker refuses a CPU limit above the host's CPU count, and GitHub runners have 2.
  cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
  if [[ "${cpus}" -lt 4 ]]; then
    sed -i.bak "s/^  cpus: 4$/  cpus: ${cpus}/" "${bk}/compose.drill.yml" && rm -f "${bk}/compose.drill.yml.bak"
    export TOOL_CPUS="${cpus}"
  fi
  if [[ -n "${APPARMOR}" ]]; then
    # compose.drill.yml reads the profile from APPARMOR_PROFILE. Checked, so a changed file fails
    # here instead of quietly running under the default profile.
    grep -q -F 'apparmor=$''{APPARMOR_PROFILE:-' "${bk}/compose.drill.yml" || { echo "integration: compose.drill.yml no longer takes APPARMOR_PROFILE" >&2; return 1; }
    export APPARMOR_PROFILE="${APPARMOR}"
  fi
  if [[ "${mode}" == backup ]]; then
    # The seed adds four objects of 100 MiB and more, one of them in a single part. BIG_MB=12 scales
    # them to 12 to 13 MiB (still multipart, so the SHA-256 path of the backup is covered) at a
    # fraction of the cost; drill/01-seed.sh passes it as --big-mb.
    export BIG_MB="${BIG_MB:-12}"
  else
    export OBJECTS="${OBJECTS:-5000}"
  fi
  if [[ -n "${NET_PREFIX}" ]]; then
    { echo "networks:"; echo "  default:"; ipam_block '    ' 44; } >>"${bk}/compose.drill.yml"
  fi
  mkdir -p "${drill}"
  export DRILL_DIR="${drill}" BK="${bk}"
  diag() { docker ps -a --filter "name=${P}-backup" --format '{{.Names}} {{.Status}}'; for c in primary target restore; do docker logs --tail 20 "${P}-backup-${c}" 2>&1 | sed "s/^/${c}: /"; done; }
  down() { "${bk}/drill/99-down.sh"; }
  "${here}/backup-ci.sh"
}

# shellcheck source=extra-modes.sh
. "${here}/extra-modes.sh"

case "${mode}" in
  distributed) run_distributed ;;
  quickstart) run_quickstart ;;
  preflight) run_preflight ;;
  consumer) run_consumer ;;
  twosite) run_twosite ;;
  extkms | extkms-full) run_extkms ;;
  hsm) run_hsm ;;
  kmsha) run_kmsha ;;
  kubernetes) run_kubernetes ;;
  hardened) run_hardened ;;
  encryption) run_encryption ;;
  backup | backup-large) run_backup ;;
  *) echo "integration: unknown mode ${mode}" >&2; exit 2 ;;
esac
