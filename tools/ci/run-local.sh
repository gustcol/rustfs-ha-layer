#!/usr/bin/env bash
# Run the integration jobs of CI on a Docker host, with the same script, images and environment.
#
#   tools/ci/run-local.sh <distributed|hardened|encryption|backup|preflight|consumer|twosite|extkms|hsm|kmsha|kubernetes|all>
#
#   CI_REMOTE=host        run over ssh: the tree is copied with rsync to a scratch directory on the
#                         host, the suite runs there, the log is fetched, the directory is removed.
#                         Without it the suite runs on this machine (Docker needed).
#   CI_APPARMOR_PROFILE   AppArmor profile for the RustFS containers, for hosts where the stock
#                         profile blocks unix sockets. Leave empty to match GitHub runners.
#   CI_NET_PREFIX         for example 10.251: give each stack its own /24 (a, b, c, d) instead of a
#                         Docker default pool, on hosts where those are used up
#   CI_FAULT=1            break one check on purpose (encryption, backup); the suite must FAIL
#   CI_PASS               names of more variables to forward to the host, for example "TWOSITE_S3_PORT EXTKMS_SCRIPTS"
#   CI_TIMEOUT            seconds per suite (default 1500)
#   CI_LOG_DIR            where the logs go (default ${TMPDIR:-/tmp}/rustfsha-ci-logs)
#
# Containers, volumes and networks are named rustfsha-ci-<random>-*. The last line printed for
# each suite is PASS or FAIL with the failing step. Exit status 0 only when every suite passed.
# Run it before pushing changes that touch deploy/, scripts/ or tools/ci/.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/../.." && pwd)"
suites=(distributed hardened encryption backup preflight consumer twosite extkms hsm kmsha)
case "${1:-}" in
  all) run=("${suites[@]}") ;;
  distributed | hardened | encryption | backup | preflight | consumer | twosite | extkms | extkms-full | hsm | kmsha | kubernetes) run=("$1") ;;
  *) sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
host="${CI_REMOTE:-}"
timeout_s="${CI_TIMEOUT:-1500}"
logdir="${CI_LOG_DIR:-${TMPDIR:-/tmp}/rustfsha-ci-logs}"
mkdir -p "${logdir}"
prefix="${CI_PREFIX:-rustfsha-ci-$(openssl rand -hex 3)}"
stamp="$(date +%Y%m%d-%H%M%S)"
scratch="" remote_pid=""

rssh() { ssh -o BatchMode=yes -o ConnectTimeout=15 "${host}" "$@"; }

# shellcheck disable=SC2317,SC2329  # called from the EXIT trap
cleanup() {
  if [[ -n "${host}" && -n "${scratch}" ]]; then
    # Only our own process, by PID; the suite's own trap then removes its containers.
    if [[ -n "${remote_pid}" ]]; then rssh "kill ${remote_pid} 2>/dev/null; sleep 20; rm -rf '${scratch}'" || true; else rssh "rm -rf '${scratch}'" || true; fi
  fi
}
trap cleanup EXIT

envs="CI_PREFIX='${prefix}' CI_APPARMOR_PROFILE='${CI_APPARMOR_PROFILE:-}' CI_FAULT='${CI_FAULT:-}' CI_NET_PREFIX='${CI_NET_PREFIX:-}'"
# CI_PASS="NAME ..." forwards more variables to the host (ports, EXTKMS_SCRIPTS and the like).
for v in ${CI_PASS:-}; do envs+=" ${v}='${!v:-}'"; done
if [[ -n "${host}" ]]; then
  # shellcheck disable=SC2016  # $HOME is expanded on the host
  scratch="$(rssh 'mktemp -d "$HOME/rustfsha-ci-run.XXXXXX"')"
  echo "run-local: copying the tree to ${host}:${scratch}"
  # Tracked files and new files that are not ignored: what a commit of the working tree would hold.
  ( cd "${root}" && git ls-files -z --cached --others --exclude-standard ) |
    rsync -a --ignore-missing-args --from0 --files-from=- -e 'ssh -o BatchMode=yes' "${root}/" "${host}:${scratch}/tree/"
  rssh "mkdir -p '${scratch}/tmp'"
fi

fail=0
results=()
for s in "${run[@]}"; do
  log="${logdir}/${s}-${stamp}.log"
  echo "run-local: ${s} (log ${log})"
  if [[ -n "${host}" ]]; then
    remote_pid="$(rssh "cd '${scratch}/tree' && TMPDIR='${scratch}/tmp' ${envs} setsid nohup bash -c 'tools/ci/integration.sh ${s} > ../${s}.log 2>&1; echo \$? > ../${s}.done' > /dev/null 2>&1 < /dev/null & echo \$!")"
    offset=0 waited=0
    while ! rssh "test -f '${scratch}/${s}.done'"; do
      sleep 10
      waited=$((waited + 10))
      # Stream new lines, at most 200 per poll, so the output stays bounded.
      chunk="$(rssh "tail -c +$((offset + 1)) '${scratch}/${s}.log' | head -c 20000" || true)"
      if [[ -n "${chunk}" ]]; then
        printf '%s' "${chunk}" | tee -a "${log}" | head -n 200
        offset=$((offset + ${#chunk}))
      fi
      if [[ "${waited}" -ge "${timeout_s}" ]]; then
        echo "run-local: ${s} timed out after ${timeout_s}s, stopping it" >&2
        rssh "kill ${remote_pid} 2>/dev/null; sleep 30" || true
        break
      fi
    done
    rssh "cat '${scratch}/${s}.log'" >"${log}" || true
    rc="$(rssh "cat '${scratch}/${s}.done' 2>/dev/null" || echo 124)"
    remote_pid=""
    tail -n 25 "${log}"
  else
    rc=0
    ( cd "${root}" && CI_PREFIX="${prefix}" timeout "${timeout_s}" tools/ci/integration.sh "${s}" ) >"${log}" 2>&1 || rc=$?
    tail -n 25 "${log}"
  fi
  last="$(grep -E '^(PASS|FAIL) integration ' "${log}" | tail -1 || true)"
  [[ -n "${last}" ]] || last="FAIL integration ${s}: no result line (exit ${rc})"
  [[ "${rc}" == 0 && "${last}" == PASS* ]] || fail=1
  results+=("${last}")
done
echo "---- run-local summary"
printf '%s\n' "${results[@]}"
exit "${fail}"
