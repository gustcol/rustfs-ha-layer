#!/usr/bin/env bash
# Control script for the encrypted RustFS HA stacks.
#
#   ./stack.sh init                      certificates, secrets, .env (idempotent)
#   ./stack.sh up readonly|distributed   start a stack with the current switches (ENC_OBS, ENC_EXTRA_COMPOSE_FILES,
#                                        ENC_APPARMOR_PROFILE, ENC_OBS_RULES_DIR are remembered, see below)
#   ./stack.sh stop | down | ps | logs [service]
#   ./stack.sh compose readonly|distributed <docker compose args>   docker compose with this stack's files
#   ./stack.sh unseal readonly|distributed   unseal OpenBao after a restart or a recreate (demo: key from
#                                        the stored init file; HA: the seal instance, nodes follow)
#   ./stack.sh mode readonly|distributed classical|hybrid|strict   recreate only HAProxy with that TLS mode
#   ./stack.sh env                       print endpoints and the client options for the current switches
#   ./stack.sh reader-user                create a read-only IAM user (secrets/reader/) for clients of the replicas
#   ./stack.sh bucket <name>             create a bucket and, for ENC_SSE=sse-s3, enable default encryption
#
# The three switches (environment variables, or edit .env):
#   ENC_SCHEME    https | http
#   ENC_TLS_MODE  classical | hybrid | strict
#   ENC_SSE       off | sse-s3 | sse-c
#   ENC_OBS=1     add an OTLP Collector and a Prometheus on a separate "mon" network, nodes push metrics
#                 (rules directory: ENC_OBS_RULES_DIR)
#   ENC_DEBUG_PUBLISH=1  publish the OpenBao API and the HAProxy stats page on the bind address (off by default)
#   ENC_EXTRA_COMPOSE_FILES="a.yml b.yml"  extra compose files appended last, as -f (supported hook for overrides)
#   ENC_PORT_BASE=N  first of 24 consecutive host ports (default: first free block found by init)
#   ENC_SUBNET_BASE=N  second octet where the search for free 10.N.0.0/24 subnets starts (default 230);
#                 init skips subnets of existing Docker networks, up re-checks and moves if one was taken
#   ENC_KMS_HA=1  three-node OpenBao (raft, Transit auto-unseal, TCP load balancer) instead of one node
#   ENC_APPARMOR_PROFILE=<name>  run every container under that loaded AppArmor profile
# The last four switches (ENC_OBS, ENC_EXTRA_COMPOSE_FILES, ENC_APPARMOR_PROFILE, ENC_OBS_RULES_DIR) are
# remembered by "up" in .stack-switches.<topology> and printed on every up. Later commands (up, unseal,
# mode, compose, scripts/pq/kms-restart.sh) use them even from a fresh shell. "up" refuses to drop or
# change a remembered one that the command line sets differently unless ENC_CHANGE_SWITCHES=1.
# "destroy" forgets them. Start and recreate the stack with "stack.sh up", not with a raw
# "docker compose up --force-recreate": that one waits about 7 minutes on the sealed OpenBao
# healthcheck and exits 1 (and it needs these files typed by hand).
# "down" keeps volumes. "destroy" removes them as well (this project's volumes only).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${HERE}"
STATE="${HERE}/.stack-state"
# shellcheck source=/dev/null
. "${HERE}/../../scripts/pq/lib.sh"

die() { echo "error: $*" >&2; exit 1; }

port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

rand_hex() { openssl rand -hex "$1"; }

# Free /24 subnets for the two edge networks (fixed so that the load balancer address can be
# listed as the only trusted proxy). Existing docker networks are avoided. Adds only what is missing.
used_subnets() { { docker network ls -q | xargs docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null || true; } | tr '\n' ' '; }

ensure_subnets() {
  local used n key
  # Subnets of existing networks plus the ones already reserved in .env for the other topology.
  used="$(used_subnets) $(sed -n 's/^ENC_SUBNET_[A-Z]*=//p' .env | tr '\n' ' ')"
  # Second octet to start searching from (10.<n>.0.0/24). ENC_SUBNET_BASE moves the search, for
  # example to keep two encrypted stacks on one host apart, or away from other projects.
  n="${ENC_SUBNET_BASE:-230}"
  case "${n}" in ''|*[!0-9]*) die "ENC_SUBNET_BASE must be a number from 1 to 250" ;; esac
  for key in RO DIST; do
    grep -q "^ENC_SUBNET_${key}=" .env && continue
    while [ "${n}" -le 250 ]; do
      case " ${used} " in *" 10.${n}."*) n=$((n + 1)); continue ;; esac
      break
    done
    [ "${n}" -le 250 ] || die "no free 10.N.0.0/24 subnet from ENC_SUBNET_BASE (${ENC_SUBNET_BASE:-230}) to 250; set a lower ENC_SUBNET_BASE"
    printf 'ENC_SUBNET_%s=10.%s.0.0/24\n' "${key}" "${n}" >>.env
    n=$((n + 1))
  done
}

# Group ownership and modes of everything secret. The group is a dedicated numeric gid
# (ENC_SECRET_GID, default 10443) that the containers get through group_add; it does not need to
# exist on the host. Nothing is readable by "other". On a Linux host without root, the chgrp runs
# in a throwaway container (root inside the container).
owner_only() {
  local d
  for d in certs secrets; do
    [ -d "${d}" ] || continue
    find "${d}" -type d -exec chmod 0700 {} +
    find "${d}" -type f -exec chmod 0600 {} +
  done
}

# Numeric group of a path (GNU stat, then BSD stat).
gid_of() { stat -c %g "$1" 2>/dev/null || stat -f %g "$1"; }

# Secrets and keys get group bits only after every path is verified to carry ENC_SECRET_GID.
# Fails closed: if the group cannot be set, everything stays owner-only (0700/0600) and the
# command stops, because opening group bits would expose the files to whatever group they already
# had (often the operator's primary group). ENC_OPERATOR_UID_CONTAINERS=1 is the explicit opt-in for
# setups where the containers run as the operator's uid and need no group access.
fix_perms() {
  local gid="${ENC_SECRET_GID:-10443}" d p bad=""
  [ ! -f .env ] || chmod 0600 .env
  if [ "${ENC_OPERATOR_UID_CONTAINERS:-0}" = 1 ]; then
    owner_only
    echo "ENC_OPERATOR_UID_CONTAINERS=1: certificates and secrets stay owner-only (0700/0600)" >&2
    return 0
  fi
  for d in certs secrets; do
    [ -d "${d}" ] || continue
    if [ "$(id -u)" = 0 ]; then
      chgrp -R "${gid}" "${d}" 2>/dev/null || true
    else
      docker run --rm --user 0:0 -v "${HERE}/${d}:/d" "${TOOLS_IMAGE}" chown -R "$(id -u):${gid}" /d >/dev/null 2>&1 || true
    fi
    while IFS= read -r -d '' p; do
      if [ "$(gid_of "${p}")" != "${gid}" ]; then bad="${p}"; break; fi
    done < <(find "${d}" -print0)
    [ -z "${bad}" ] || break
  done
  if [ -n "${bad}" ]; then
    owner_only
    cat >&2 <<MSG
error: could not give ${bad} the group ${gid} (ENC_SECRET_GID).
Certificates and secrets were left owner-only (0700/0600), so the containers cannot read them yet.
Fix one of these, then run the command again:
  - run stack.sh as root, or as a user that may run 'docker run --user 0:0' with bind mounts
    (Docker Desktop and some rootless setups cannot change the group of a bind-mounted path);
  - or run: sudo chgrp -R ${gid} ${HERE}/certs ${HERE}/secrets
  - or, only if every container runs as your own uid, set ENC_OPERATOR_UID_CONTAINERS=1.
MSG
    return 1
  fi
  for d in certs secrets; do
    [ -d "${d}" ] || continue
    find "${d}" -type d -exec chmod 0750 {} +
    find "${d}" -type f -exec chmod 0640 {} +
  done
  # Owner-only: the CA key, the stats password and the OpenBao init files (root token, unseal key).
  [ ! -f certs/ca/ca.key ] || chmod 0600 certs/ca/ca.key
  [ ! -f secrets/stats-password ] || chmod 0600 secrets/stats-password
  find secrets -maxdepth 1 -name 'openbao-*init-*.json' -exec chmod 0600 {} + 2>/dev/null || true
  # The top-level secrets directory stays owner-only: every container mounts a subdirectory, so
  # none needs to traverse it, and no other local user can list it.
  [ ! -d secrets ] || chmod 0700 secrets
}

cmd_init() {
  umask 027
  "${HERE}/gen-certs.sh"
  if [ ! -f .env ]; then
    ( umask 077
      cp .env.example .env
      local base="${ENC_PORT_BASE:-}" p ok
      if [ -z "${base}" ]; then
        base=19600
        while :; do
          ok=1
          for p in $(seq "${base}" $((base + 23))); do port_free "${p}" || { ok=0; break; }; done
          [ "${ok}" -eq 1 ] && break
          base=$((base + 24))
        done
      else
        for p in $(seq "${base}" $((base + 23))); do
          port_free "${p}" || echo "warning: port ${p} is already in use; pick another ENC_PORT_BASE" >&2
        done
      fi
      sed -i.bak "s/^ENC_PORT_BASE=.*/ENC_PORT_BASE=${base}/" .env
      rm -f .env.bak
    )
    chmod 600 .env
  fi
  ensure_subnets
  mkdir -p secrets/root secrets/root-replica secrets/ro secrets/dist secrets/stats secrets/iam
  if [ ! -f secrets/root/root-access-key ]; then
    printf 'rfs%s' "$(rand_hex 8)" >secrets/root/root-access-key
    rand_hex 24 | tr -d '\n' >secrets/root/root-secret-key
  fi
  # Replicas get their own random root credential, different from the writer's and given to
  # nobody: clients use the writer's credentials or a read-only IAM user, never a replica's.
  if [ ! -f secrets/root-replica/root-access-key ]; then
    printf 'rep%s' "$(rand_hex 8)" >secrets/root-replica/root-access-key
    rand_hex 24 | tr -d '\n' >secrets/root-replica/root-secret-key
  fi
  # IAM master key (RUSTFS_IAM_MASTER_KEY): without it RustFS writes IAM users, secret keys included,
  # as plain JSON to the data drives. One key for every node of the stack (the replicas read what
  # the writer wrote). Keep a copy apart from the data: with a wrong key the users look gone.
  # Never regenerated by init; existing IAM records need the key they were written with.
  if [ ! -f secrets/iam/iam_master_key ]; then
    ( umask 077; rand_hex 32 | tr -d '\n' >secrets/iam/iam_master_key )
  fi
  # HAProxy stats: the plaintext password stays on the host (mode 600); the container only gets a
  # userlist with a password hash.
  if [ ! -f secrets/stats/userlist.cfg ]; then
    ( umask 077
      rand_hex 16 | tr -d '\n' >secrets/stats-password
      printf 'userlist stats_users\n  user admin password %s\n' "$(openssl passwd -6 -stdin <secrets/stats-password)" >secrets/stats/userlist.cfg )
  fi
  chmod 700 secrets
  fix_perms || exit 1
  echo "init done (.env and secrets/ are gitignored; nothing printed)"
}

# The switches that decide which compose files make up the stack. They are remembered per topology in
# .stack-switches.<topology> by "up", so a later command from a fresh shell (up, unseal, mode, compose,
# scripts/pq/kms-restart.sh) rebuilds the same stack instead of an unhardened or unmonitored one.
# Order of precedence: variable set on the command line, then the remembered value, then .env.
# "up" refuses to drop or change a remembered value unless ENC_CHANGE_SWITCHES=1.
SWITCH_VARS="ENC_OBS ENC_EXTRA_COMPOSE_FILES ENC_APPARMOR_PROFILE ENC_OBS_RULES_DIR"

load() {
  [ -f .env ] || die "run ./stack.sh init first"
  # Command-line environment wins over .env for the switches. "set" is tracked apart from "empty":
  # an explicit empty value asks to drop an override.
  local sch="${ENC_SCHEME:-}" mode="${ENC_TLS_MODE:-}" sse="${ENC_SSE:-}" mint="${ENC_MIN_TLS:-}" ha="${ENC_KMS_HA:-}"
  local dbg="${ENC_DEBUG_PUBLISH:-}" pb="${ENC_PORT_BASE:-}" v
  for v in ${SWITCH_VARS}; do
    eval "if [ \"\${${v}+x}\" ]; then CMD_SET_${v}=1; CMD_VAL_${v}=\"\${${v}}\"; else CMD_SET_${v}=''; CMD_VAL_${v}=''; fi"
  done
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
  # A value that only repeats what .env says is not a decision made on the command line. The pq scripts
  # source .env with export (ENC_OBS=0), and that must not look like "drop monitoring".
  for v in ${SWITCH_VARS}; do
    if [ "${ENC_CHANGE_SWITCHES:-0}" != 1 ] && eval "[ -n \"\${CMD_SET_${v}}\" ]" && grep -q "^${v}=" .env; then
      local envval
      envval="$(bash -c ". ./.env; printf %s \"\${${v}-}\"")"
      if eval "[ \"\${CMD_VAL_${v}}\" = \"\${envval}\" ]"; then eval "CMD_SET_${v}=''"; fi
    fi
  done
  [ -z "${sch}" ] || ENC_SCHEME="${sch}"
  [ -z "${mode}" ] || ENC_TLS_MODE="${mode}"
  [ -z "${sse}" ] || ENC_SSE="${sse}"
  [ -z "${mint}" ] || ENC_MIN_TLS="${mint}"
  [ -z "${ha}" ] || ENC_KMS_HA="${ha}"
  [ -z "${dbg}" ] || ENC_DEBUG_PUBLISH="${dbg}"
  [ -z "${pb}" ] || ENC_PORT_BASE="${pb}"
  TOPOLOGY="${1:-}"
  if [ -z "${TOPOLOGY}" ] && [ -f "${STATE}" ]; then TOPOLOGY="$(cat "${STATE}")"; fi
  SAVED_FILE="${HERE}/.stack-switches.${TOPOLOGY}"
  SAVED_EXISTS=""
  [ -z "${TOPOLOGY}" ] || [ ! -f "${SAVED_FILE}" ] || SAVED_EXISTS=1
  for v in ${SWITCH_VARS}; do
    local sv=""
    # shellcheck source=/dev/null
    [ -z "${SAVED_EXISTS}" ] || sv="$(unset "${v}"; . "${SAVED_FILE}"; eval "printf %s \"\${${v}-}\"")"
    eval "SAVED_VAL_${v}=\${sv}"
    if eval "[ -n \"\${CMD_SET_${v}}\" ]"; then eval "${v}=\"\${CMD_VAL_${v}}\""
    elif [ -n "${SAVED_EXISTS}" ]; then eval "${v}=\${sv}"; fi
  done
  ENC_OBS="${ENC_OBS:-0}"; ENC_DEBUG_PUBLISH="${ENC_DEBUG_PUBLISH:-0}"
  export ENC_SECRET_GID="${ENC_SECRET_GID:-10443}"
  ENC_KMS_HA="${ENC_KMS_HA:-0}"
  export ENC_KMS_HA
  case "${ENC_SCHEME}" in https|http) ;; *) die "ENC_SCHEME must be https or http" ;; esac
  case "${ENC_TLS_MODE}" in classical|hybrid|strict) ;; *) die "ENC_TLS_MODE must be classical, hybrid or strict" ;; esac
  case "${ENC_SSE}" in off|sse-s3|sse-c) ;; *) die "ENC_SSE must be off, sse-s3 or sse-c" ;; esac
  case "${TOPOLOGY}" in
    readonly) SUFFIX=ro; OFF=0 ;;
    distributed) SUFFIX=dist; OFF=12 ;;
    *) die "topology must be readonly or distributed" ;;
  esac
  export COMPOSE_PROJECT_NAME="${ENC_PROJECT_BASE}-${SUFFIX}"
  export ENC_SUFFIX="${SUFFIX}"
  local up_suffix
  up_suffix="$(echo "${SUFFIX}" | tr '[:lower:]' '[:upper:]')"
  eval "ENC_KMS_WRITER_ROLE_ID=\${ENC_KMS_WRITER_ROLE_ID_${up_suffix}:-}"
  eval "ENC_KMS_READER_ROLE_ID=\${ENC_KMS_READER_ROLE_ID_${up_suffix}:-}"
  export ENC_KMS_WRITER_ROLE_ID ENC_KMS_READER_ROLE_ID
  eval "ENC_SUBNET=\${ENC_SUBNET_${up_suffix}:-}"
  [ -n "${ENC_SUBNET}" ] || die "no subnet for ${TOPOLOGY} in .env (ENC_SUBNET_${up_suffix}); run ./stack.sh init on a fresh .env or add it, for example ENC_SUBNET_${up_suffix}=10.231.0.0/24"
  export ENC_SUBNET ENC_LB_IP="${ENC_SUBNET%.0/24}.250"
  # Monitoring networks (ENC_OBS=1) sit in the same second octet as the edge subnet, so the search that
  # keeps 10.N free of other Docker networks covers them: otlp is 10.N.2.0/24 (collector .250), mon is
  # 10.N.1.0/24 (HAProxy .250). Fixed so that the receiver and the exporter can bind one address.
  export ENC_MON_SUBNET="${ENC_SUBNET%.0.0/24}.1.0/24" ENC_MON_IP="${ENC_SUBNET%.0.0/24}.1.250"
  export ENC_OTLP_SUBNET="${ENC_SUBNET%.0.0/24}.2.0/24" ENC_OTLP_IP="${ENC_SUBNET%.0.0/24}.2.250"
  # Basic auth over plain HTTP is only acceptable on loopback.
  if [ "${ENC_SCHEME}" = http ] && [ "${ENC_DEBUG_PUBLISH}" = 1 ]; then
    case "${ENC_BIND_ADDR:-127.0.0.1}" in 127.*|::1) ;; *) die "ENC_DEBUG_PUBLISH with ENC_SCHEME=http needs a loopback ENC_BIND_ADDR (stats uses Basic auth)" ;; esac
  fi
  export ENC_EDGE_PORT=$((ENC_PORT_BASE + OFF))
  export ENC_STATS_PORT=$((ENC_PORT_BASE + OFF + 1))
  export ENC_WRITER_PORT=$((ENC_PORT_BASE + OFF + 2))
  export ENC_BAO_PORT=$((ENC_PORT_BASE + OFF + 3))
  if [ "${ENC_SCHEME}" = https ]; then
    export ENC_TLS_PATH=/tls ENC_EDGE_CPORT=8443
  else
    export ENC_TLS_PATH="" ENC_EDGE_CPORT=8080
  fi
  if [ "${ENC_SSE}" = sse-s3 ]; then export ENC_KMS_ENABLE=true; else export ENC_KMS_ENABLE=false; fi
  export ENC_KMS_ADDRESS=https://openbao:8200
  # Groups and minimum TLS version of the HAProxy to node hop (see haproxy/*.cfg).
  case "${ENC_TLS_MODE}" in
    classical) export ENC_SERVER_CURVES="X25519:P-256" ENC_SERVER_MIN_TLS="${ENC_MIN_TLS:-TLSv1.2}" ;;
    strict) export ENC_SERVER_CURVES="X25519MLKEM768" ENC_SERVER_MIN_TLS="TLSv1.3" ;;
    *)
      if [ "${ENC_BACKEND_STRICT:-1}" = 1 ]; then
        export ENC_SERVER_CURVES="X25519MLKEM768" ENC_SERVER_MIN_TLS="TLSv1.3"
      else
        export ENC_SERVER_CURVES="X25519MLKEM768:X25519:P-256" ENC_SERVER_MIN_TLS="${ENC_MIN_TLS:-TLSv1.2}"
      fi
      ;;
  esac
  if [ "${ENC_KMS_HA}" = 1 ]; then
    KMS_FILE=docker-compose.openbao-ha.yml; KMS_PROFILE=kmsha; KMS_AA=docker-compose.apparmor.kmsha.yml
  else
    KMS_FILE=docker-compose.openbao.yml; KMS_PROFILE=kms; KMS_AA=docker-compose.apparmor.kms.yml
  fi
  COMPOSE_FILES=(-f "docker-compose.${TOPOLOGY}.yml" -f "${KMS_FILE}")
  if [ "${ENC_OBS}" = 1 ]; then
    COMPOSE_FILES+=(-f docker-compose.obs.yml -f "docker-compose.obs.${TOPOLOGY}.yml")
    if [ -z "${ENC_OBS_RULES_DIR:-}" ]; then
      echo "note: ENC_OBS=1 without ENC_OBS_RULES_DIR: Prometheus starts with no alert rules" >&2
    else
      export ENC_OBS_RULES_DIR
    fi
  fi
  if [ "${ENC_DEBUG_PUBLISH}" = 1 ]; then COMPOSE_FILES+=(-f docker-compose.debug-ports.yml); fi
  # Supported hook for site overrides (names relative to this directory): appended after the
  # stack's own files and before the AppArmor overlays. Unset or empty changes nothing.
  if [ -n "${ENC_EXTRA_COMPOSE_FILES:-}" ]; then
    local f
    for f in ${ENC_EXTRA_COMPOSE_FILES}; do COMPOSE_FILES+=(-f "${f}"); done
  fi
  # AppArmor overlays come last, after the stack's own files and the extra files.
  # Optional confined AppArmor profile for every container (ENC_APPARMOR_PROFILE=<loaded profile>).
  if [ -n "${ENC_APPARMOR_PROFILE:-}" ]; then
    export ENC_APPARMOR_PROFILE
    COMPOSE_FILES+=(-f "docker-compose.apparmor.${TOPOLOGY}.yml" -f "${KMS_AA}")
    [ "${ENC_OBS}" != 1 ] || COMPOSE_FILES+=(-f docker-compose.apparmor.obs.yml)
  fi
  # The OpenBao services sit in the "kms" (single node) or "kmsha" (three nodes) profile: they
  # only start for ENC_SSE=sse-s3, but stop/down/ps always see them.
  export COMPOSE_PROFILES="${KMS_PROFILE}"
}

dc() { docker compose "${COMPOSE_FILES[@]}" "$@"; }

# Bootstrap phase, then tighten the group and modes of whatever it wrote.
boot() { "${HERE}/openbao-bootstrap.sh" "$@"; fix_perms || exit 1; }

# Start the stack. A host port that another project took between "init" and now is the usual
# reason for a failure here: say which port and how to pick another block.
run_up() {
  local log rc=0
  log="$(mktemp)"
  dc up -d --wait >"${log}" 2>&1 || rc=$?
  cat "${log}"
  if [ "${rc}" -ne 0 ] && grep -Eqi 'address already in use|port is already allocated|failed to bind' "${log}"; then
    local port
    port="$(grep -Eo '(0\.0\.0\.0|127\.0\.0\.1|\[::\]|[0-9.]+):[0-9]{4,5}' "${log}" | head -1 | sed 's/.*://')"
    echo "error: host port ${port:-unknown} is already in use by another project. This stack uses ENC_PORT_BASE (${ENC_PORT_BASE}) to +23." >&2
    echo "       Pick another block: edit ENC_PORT_BASE in .env (or run ENC_PORT_BASE=<n> ./stack.sh up ...) and run up again." >&2
  fi
  rm -f "${log}"
  return "${rc}"
}

# The subnet in .env was free at init; another project may have taken it since. If this project's
# edge network does not exist yet and the subnet is in use, reserve a new one before starting.
recheck_subnet() {
  local key
  key="$(echo "${ENC_SUFFIX}" | tr '[:lower:]' '[:upper:]')"
  docker network inspect "${COMPOSE_PROJECT_NAME}_edge" >/dev/null 2>&1 && return 0
  case " $(used_subnets) " in
    *" ${ENC_SUBNET} "*)
      echo "subnet ${ENC_SUBNET} is now used by another network; reserving a new one for ${TOPOLOGY}" >&2
      grep -v "^ENC_SUBNET_${key}=" .env >.env.new || true
      chmod 600 .env.new && mv .env.new .env
      ensure_subnets
      return 1 ;;
  esac
  return 0
}

# RustFS nodes that exited because the KMS was sealed or unreachable at their start come back
# through their restart policy, but each restart is delayed independently and a restarting peer has
# no DNS name, so the cluster's start-up (which needs every peer) does not converge on its own (seen
# on the Linux test host: still crash-looping after several minutes). If any RustFS container of this project is not
# running and healthy, restart all of them together, once, after the KMS is unsealed.
recover_nodes() {
  local names n bad=0
  names="$(docker ps -a --format '{{.Names}}' --filter "name=^${COMPOSE_PROJECT_NAME}-(node|writer|replica)" | sort)"
  [ -n "${names}" ] || return 0
  for n in ${names}; do
    [ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "${n}" 2>/dev/null)" = healthy ] || bad=1
  done
  [ "${bad}" = 1 ] || return 0
  echo "restarting the RustFS nodes together (some were not healthy after a KMS outage)"
  # shellcheck disable=SC2086  # container names, no spaces
  docker restart ${names} >/dev/null
}

# Another copy of this directory on the same host with the same ENC_PROJECT_BASE would share
# container, network and volume names, and its "down" or "destroy" would remove this stack's data.
# Compose labels every container with the directory it was started from; refuse to act on a project
# that another directory owns.
check_owner() {
  local d
  d="$(docker ps -a --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null | sort -u | grep -vx "${HERE}" | head -1 || true)"
  [ -z "${d}" ] || die "project ${COMPOSE_PROJECT_NAME} belongs to another directory (${d}); set a different ENC_PROJECT_BASE in .env for this copy"
}

# Refuse to drop or change a remembered switch silently: an override that was part of the stack
# (hardening, monitoring, AppArmor profile) must not disappear because a later command came from a
# shell without the variable. Only a variable that is set on the command line and differs from the
# remembered value counts; ENC_CHANGE_SWITCHES=1 says the change is intended.
check_switch_change() {
  local v changed="" cmd saved
  [ -n "${SAVED_EXISTS}" ] || return 0
  for v in ${SWITCH_VARS}; do
    eval "cmd=\${CMD_VAL_${v}}; saved=\${SAVED_VAL_${v}}"
    eval "[ -n \"\${CMD_SET_${v}}\" ]" || continue
    [ "${cmd}" != "${saved}" ] || continue
    case "${saved}" in ''|0) continue ;; esac
    changed="${changed}  ${v}: was '${saved}', now '${cmd}'"$'\n'
  done
  [ -n "${changed}" ] || return 0
  [ "${ENC_CHANGE_SWITCHES:-0}" != 1 ] || { echo "ENC_CHANGE_SWITCHES=1: changing the remembered switches" >&2; return 0; }
  printf 'error: this stack was started with switches that the command line now changes or drops:\n%s' "${changed}" >&2
  echo "Run it without those variables to keep what the stack uses, or set ENC_CHANGE_SWITCHES=1 to change them on purpose." >&2
  exit 1
}

# Remember the switches (mode 600, gitignored) and print them, so every up shows what it started.
save_switches() {
  local v val
  ( umask 077
    : >"${SAVED_FILE}.new"
    for v in ${SWITCH_VARS}; do
      eval "val=\${${v}-}"
      printf '%s=%q\n' "${v}" "${val}" >>"${SAVED_FILE}.new"
    done
    mv "${SAVED_FILE}.new" "${SAVED_FILE}" )
  echo "switches: ENC_OBS=${ENC_OBS} ENC_EXTRA_COMPOSE_FILES='${ENC_EXTRA_COMPOSE_FILES:-}' ENC_APPARMOR_PROFILE='${ENC_APPARMOR_PROFILE:-}' ENC_OBS_RULES_DIR='${ENC_OBS_RULES_DIR:-}' (remembered in .stack-switches.${TOPOLOGY})"
}

cmd_up() {
  load "${1:-}"
  check_owner
  recheck_subnet || load "${1:-}"
  check_switch_change
  echo "${TOPOLOGY}" >"${STATE}"
  save_switches
  if [ "${ENC_SSE}" = sse-s3 ] && [ "${ENC_KMS_HA}" = 1 ]; then
    dc up -d openbao-seal
    boot "${TOPOLOGY}" seal
    dc up -d openbao1
    boot "${TOPOLOGY}" node1
    dc up -d openbao2 openbao3
    boot "${TOPOLOGY}" join
    boot "${TOPOLOGY}" configure
    load "${TOPOLOGY}"
  elif [ "${ENC_SSE}" = sse-s3 ]; then
    dc up -d openbao
    boot "${TOPOLOGY}"
    # Role ids were written to .env by the bootstrap; reload them.
    load "${TOPOLOGY}"
  fi
  if [ "${ENC_SSE}" = sse-s3 ]; then
    recover_nodes
    run_up
  else
    COMPOSE_PROFILES="" run_up
  fi
  # cmd_reader_user re-reads .env, so keep the values this stack was started with for the message.
  local banner="stack ${COMPOSE_PROJECT_NAME} is up: scheme=${ENC_SCHEME} tls_mode=${ENC_TLS_MODE} sse=${ENC_SSE}"
  cmd_reader_user >/dev/null
  echo "${banner}"
}

# Change only the TLS mode: recreates HAProxy and nothing else.
cmd_mode() {
  ENC_TLS_MODE="${2:?classical|hybrid|strict}"
  load "${1:-}"
  COMPOSE_PROFILES="" dc up -d --no-deps haproxy >/dev/null 2>&1
  echo "${COMPOSE_PROJECT_NAME}: HAProxy now runs tls_mode=${ENC_TLS_MODE}"
}

cmd_env() {
  load "${1:-}"
  local host="${ENC_BIND_ADDR}"
  echo "ENC_TOPOLOGY=${TOPOLOGY}"
  echo "ENC_SCHEME=${ENC_SCHEME}"
  echo "ENC_TLS_MODE=${ENC_TLS_MODE}"
  echo "ENC_SSE=${ENC_SSE}"
  echo "ENDPOINT=${ENC_SCHEME}://${host}:${ENC_EDGE_PORT}"
  echo "WRITER_ENDPOINT=${ENC_SCHEME}://${host}:${ENC_WRITER_PORT}"
  echo "ENDPOINT_HOSTNAME_FOR_TLS=localhost"
  if [ "${ENC_SCHEME}" = https ]; then echo "CA_BUNDLE=${HERE}/certs/ca/ca.crt"; fi
  echo "ACCESS_KEY_FILE=${HERE}/secrets/root/root-access-key"
  echo "SECRET_KEY_FILE=${HERE}/secrets/root/root-secret-key"
  case "${ENC_SSE}" in
    sse-s3) echo "S3_SSE_ARGS=(none per request: bucket default encryption AES256 is set by './stack.sh bucket NAME')" ;;
    sse-c) echo "S3_SSE_ARGS=--sse-c AES256 --sse-c-key <32 raw bytes you generate>  (aws s3api put-object/get-object)" ;;
    off) echo "S3_SSE_ARGS=(none)" ;;
  esac
  if [ "${TOPOLOGY}" = readonly ]; then echo "NOTE=writes go to WRITER_ENDPOINT; the proxy answers 405 to anything but GET/HEAD/OPTIONS"; fi
}

cmd_bucket() {
  load ""
  local name="${1:?bucket name}"
  # shellcheck source=/dev/null
  . "${HERE}/../../scripts/pq/lib.sh"
  load_env
  ENC_NET="${COMPOSE_PROJECT_NAME}_edge"
  local target="writer"
  [ "${TOPOLOGY}" = readonly ] || target="node0"
  s3 "${target}" s3api create-bucket --bucket "${name}" >/dev/null
  if [ "${ENC_SSE}" = sse-s3 ]; then
    s3 "${target}" s3api put-bucket-encryption --bucket "${name}" \
      --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
    echo "bucket ${name}: default encryption AES256 (SSE-S3 through OpenBao Transit)"
  else
    echo "bucket ${name} created (no default encryption)"
  fi
}

# Create a read-only IAM user on the writer. The IAM store lives on the shared volume, so the
# replicas pick the user up on their next IAM reload (up to about two minutes). Clients that
# only read use this user; the replicas have no credential the clients know.
cmd_reader_user() {
  load ""
  # shellcheck source=/dev/null
  . "${HERE}/../../scripts/pq/lib.sh"
  load_env
  ENC_NET="${COMPOSE_PROJECT_NAME}_edge"
  mkdir -p secrets/reader
  if [ ! -f secrets/reader/access-key ]; then
    printf 'rdr%s' "$(rand_hex 8)" >secrets/reader/access-key
    rand_hex 24 | tr -d '\n' >secrets/reader/secret-key
    chmod 750 secrets/reader
    chmod 640 secrets/reader/*
  fi
  local w="writer" ak
  [ "${TOPOLOGY}" = readonly ] || w="node0"
  ak="$(cat secrets/reader/access-key)"
  adminapi "${w}" PUT /rustfs/admin/v3/add-canned-policy?name=pq-readonly --data-binary @- >/dev/null <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::*"]}]}
JSON
  printf '{"secretKey":"%s","status":"enabled"}' "$(cat secrets/reader/secret-key)" \
    | adminapi "${w}" PUT "/rustfs/admin/v3/add-user?accessKey=${ak}" --data-binary @- >/dev/null
  adminapi "${w}" PUT "/rustfs/admin/v3/set-user-or-group-policy?policyName=pq-readonly&userOrGroup=${ak}&isGroup=false" >/dev/null
  echo "read-only user created (credentials in secrets/reader/, nothing printed)"
}

case "${1:-}" in
  reader-user) cmd_reader_user ;;
  init) cmd_init ;;
  up) cmd_up "${2:-}" ;;
  unseal) load "${2:-}"; boot "${TOPOLOGY}" unseal; recover_nodes ;;
  compose) load "${2:-}"; shift 2; dc "$@" ;;
  stop) load "${2:-}"; check_owner; dc stop ;;
  down) load "${2:-}"; check_owner; dc down ;;
  destroy) load "${2:-}"; check_owner; dc down -v; rm -f "${SAVED_FILE}" ;;
  ps) load "${2:-}"; dc ps ;;
  logs) load ""; shift; dc logs --no-color --tail 100 "$@" ;;
  env) cmd_env "${2:-}" ;;
  mode) cmd_mode "${2:-}" "${3:-}" ;;
  bucket) shift; cmd_bucket "$@" ;;
  *) sed -n 2,14p "$0"; exit 2 ;;
esac
