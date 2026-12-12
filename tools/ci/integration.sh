#!/usr/bin/env bash
# Integration tests with the official image. Each mode brings a stack up, runs a short round
# trip through it, and tears it down again.
#
#   tools/ci/integration.sh [MODE]        MODE: distributed (default), hardened, encryption, backup
#   KEEP=1 tools/ci/integration.sh MODE   leave the stack running
#
#   distributed  4 RustFS nodes behind HAProxy; HAProxy must see all four up; S3 smoke test.
#   hardened     the same stack with deploy/hardening applied (non-root, read-only root fs,
#                credentials as files); checks those properties, then the S3 smoke test.
#   encryption   deploy/encryption distributed stack, hybrid PQ TLS at the edge, SSE-S3 with
#                keys from OpenBao Transit; multipart, range and copy round trip on encrypted
#                objects (scripts/pq/s3-roundtrip.sh).
#   backup       backup drill: seed a primary, full backup to a target, restore into an empty
#                instance, compare (scripts/backup/drill steps 00, 01, 02, 07, 09).
#
# Scripts that write state (certificates, .env files) run on a temporary copy of the tree.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/../.." && pwd)"
mode="${1:-distributed}"
work="$(mktemp -d)"
start=$(date +%s)
# shellcheck disable=SC2329  # redefined by each mode, called from teardown
down() { :; }

# Each mode's down() runs from the EXIT trap, after the mode function returned, so the paths it
# uses are globals: a local would be unset there and "set -u" would end the trap early.
teardown() {
  local rc=$?
  if [[ "${rc}" -ne 0 ]]; then echo "integration ${mode}: FAILED (status ${rc})" >&2; fi
  if [[ -z "${KEEP:-}" ]]; then
    down "${rc}" >/dev/null 2>&1 || true
    # Containers leave files owned by their own users in bind-mounted directories; remove those
    # through a container when the runner user cannot.
    rm -rf "${work}" 2>/dev/null ||
      docker run --rm -v "${work}:/w" --entrypoint sh busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec -c 'rm -rf /w/* /w/.[!.]*' >/dev/null 2>&1 || true
    rm -rf "${work}" 2>/dev/null || true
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

run_distributed() {
  cd "${root}/deploy/compose"
  export RUSTFS_PROJECT_NAME="${RUSTFS_PROJECT_NAME:-rustfs-ha-ci}"
  export RUSTFS_PROXY_PORT="${RUSTFS_PROXY_PORT:-18090}" HAPROXY_STATS_PORT="${HAPROXY_STATS_PORT:-18405}"
  RUSTFS_ACCESS_KEY="$(openssl rand -hex 12)"
  RUSTFS_SECRET_KEY="$(openssl rand -hex 24)"
  HAPROXY_STATS_PASSWORD="$(openssl rand -hex 16)"
  export RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY HAPROXY_STATS_PASSWORD
  dc() { docker compose -f distributed.yaml -f "${here}/compose-haproxy-nofile.yaml" "$@"; }
  down() { [[ "$1" -eq 0 ]] || { dc ps -a; dc logs --no-color --tail 50; } >&2; dc down -v --remove-orphans; }
  dc up -d --wait --wait-timeout 420
  echo "stack healthy after $(( $(date +%s) - start ))s"
  wait_servers "${HAPROXY_STATS_PORT}" rustfs_distributed "${HAPROXY_STATS_PASSWORD}" 4
  ENDPOINT="http://127.0.0.1:${RUSTFS_PROXY_PORT}" "${here}/s3-smoke.sh"
}

run_hardened() {
  local secrets="${work}/secrets" c user ro
  "${root}/scripts/hardening/gen-secrets.sh" "${secrets}" >/dev/null
  export RUSTFS_SECRETS_DIR="${secrets}" RUSTFS_PROJECT_NAME="${RUSTFS_PROJECT_NAME:-rustfs-ha-ci-hard}"
  export RUSTFS_PROXY_PORT="${RUSTFS_PROXY_PORT:-18092}"
  # Some hosts keep all data volumes on one device; the server refuses that unless told.
  export RUSTFS_UNSAFE_BYPASS_DISK_CHECK="${RUSTFS_UNSAFE_BYPASS_DISK_CHECK:-true}"
  dc() { "${root}/scripts/hardening/compose.sh" distributed "$@"; }
  down() { [[ "$1" -eq 0 ]] || { dc ps -a; dc logs --no-color --tail 50; } >&2; dc down -v --remove-orphans; }
  dc up -d --wait --wait-timeout 420
  echo "hardened stack healthy after $(( $(date +%s) - start ))s"
  for c in $(dc ps -q); do
    read -r user ro < <(docker inspect -f '{{.Config.User}} {{.HostConfig.ReadonlyRootfs}}' "${c}")
    if [[ "${ro}" != true || -z "${user}" || "${user}" == 0 || "${user}" == 0:* || "${user}" == root* ]]; then
      echo "FAIL $(docker inspect -f '{{.Name}}' "${c}"): user '${user}', read-only root ${ro}" >&2
      return 1
    fi
  done
  echo "ok   every running container is non-root with a read-only root filesystem"
  local ids
  mapfile -t ids < <(dc ps -q)
  if grep -q -E '^(RUSTFS_ACCESS_KEY|RUSTFS_SECRET_KEY)=' < <(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${ids[@]}"); then
    echo "FAIL credentials are passed as environment variables" >&2
    return 1
  fi
  echo "ok   credentials are not in any container environment"
  set -a
  # shellcheck disable=SC1091  # written by gen-secrets.sh above
  . "${secrets}/client.env"
  set +a
  RUSTFS_ACCESS_KEY="${S3_ACCESS_KEY}" RUSTFS_SECRET_KEY="${S3_SECRET_KEY}" \
    ENDPOINT="http://127.0.0.1:${RUSTFS_PROXY_PORT}" "${here}/s3-smoke.sh"
}

run_encryption() {
  copy_tree deploy/encryption scripts/pq
  enc="${work}/tree/deploy/encryption"
  rm -rf "${enc}/certs" "${enc}/secrets" "${enc}/.env" "${enc}/.stack-state"
  export ENC_SCHEME=https ENC_TLS_MODE=hybrid ENC_SSE=sse-s3 ENC_TOPOLOGY=distributed
  down() { [[ "$1" -eq 0 ]] || "${enc}/stack.sh" logs >&2; "${enc}/stack.sh" destroy distributed; }
  "${enc}/stack.sh" init >/dev/null
  # Own project names, so a stack someone runs from the source branch on the same Docker host
  # is not reused or torn down.
  sed -i.bak 's/^ENC_PROJECT_BASE=.*/ENC_PROJECT_BASE=rustfsha-enc-ci/' "${enc}/.env" && rm -f "${enc}/.env.bak"
  # Same HAProxy file limit as the base stack needs on Linux runners (see compose-haproxy-nofile.yaml).
  cp "${here}/compose-haproxy-nofile.yaml" "${enc}/ci-haproxy-nofile.yml"
  # shellcheck disable=SC2016  # ${KMS_FILE} is text in stack.sh, not a variable here
  sed -i.bak 's|-f "${KMS_FILE}")|-f "${KMS_FILE}" -f ci-haproxy-nofile.yml)|' "${enc}/stack.sh" && rm -f "${enc}/stack.sh.bak"
  grep -q ci-haproxy-nofile.yml "${enc}/stack.sh" || { echo "integration: could not add the HAProxy file limit" >&2; return 1; }
  "${enc}/stack.sh" up distributed
  echo "encrypted stack up after $(( $(date +%s) - start ))s"
  "${work}/tree/scripts/pq/s3-roundtrip.sh"
}

run_backup() {
  local drill="${work}/drill" step cpus
  copy_tree scripts/backup
  bk="${work}/tree/scripts/backup"
  # The drill gives each instance 4 CPUs; Docker refuses a limit above the host's CPU count, and
  # GitHub runners have 2.
  cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
  [[ "${cpus}" -ge 4 ]] || sed -i.bak "s/^  cpus: 4$/  cpus: ${cpus}/" "${bk}/compose.drill.yml"
  rm -f "${bk}/compose.drill.yml.bak"
  # The rclone tool containers also default to 4 CPUs.
  [[ "${cpus}" -ge 4 ]] || export TOOL_CPUS="${cpus}"
  mkdir -p "${drill}"
  export DRILL_DIR="${drill}"
  down() { "${bk}/drill/99-down.sh"; }
  # The drill seeds 20000 objects (about 5 GB); a smaller set keeps the run to a few minutes.
  export OBJECTS="${OBJECTS:-400}"
  for step in 00-up 01-seed 02-full-backup 03-incremental 07-restore 09-consistency; do
    echo "=== ${step}"
    (cd "${drill}" && "${bk}/drill/${step}.sh")
  done
}

case "${mode}" in
  distributed) run_distributed ;;
  hardened) run_hardened ;;
  encryption) run_encryption ;;
  backup) run_backup ;;
  *) echo "integration: unknown mode ${mode}" >&2; exit 2 ;;
esac
echo "integration ${mode} passed in $(( $(date +%s) - start ))s"
