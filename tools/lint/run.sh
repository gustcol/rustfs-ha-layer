#!/usr/bin/env bash
# Lint gate: the single place that knows what the CI "Lint" job runs, and a few later checks that
# are cheap to run early. CI calls it with --all; the git hooks call it with --staged and --changed.
#
#   tools/lint/run.sh --all                     whole tree, as CI does
#   tools/lint/run.sh --staged                  files staged for commit (index content, not the work tree)
#   tools/lint/run.sh --changed BASE            files changed between BASE and HEAD (before a push)
#
# Options:
#   --only LIST      comma list of checks, or the groups lint, extra, all
#   --skip LIST      checks to leave out
#   --head REF       with --changed: the commit that will be pushed (default HEAD)
#   --ref REF        with --all: lint a clean export of REF instead of the work tree
#   --fix            apply the shellcheck suggestions that are safe to apply, then say what to do next
#   --strict         a check that cannot run (tool or docker missing) counts as a failure
#   --list           print the checks and the CI step each one matches
#   -v, --verbose    print the raw output of every check
#
# Environment:
#   LINT_REMOTE=host   rsync the tree to a scratch directory on host over ssh and run the container
#                      and stack checks there; the directory is removed at the end
#   LINT_CONTAINERS=1  never use host tools, always the pinned images
#   LINT_SERIAL=1      run the checks one after another instead of in parallel
#   LINT_APPARMOR_PROFILE=name  AppArmor profile for the container checks (default: Docker's default; with LINT_REMOTE,
#                       rustfs-hardening-default when the host has it loaded)
#
# Tool versions and image digests are in tools/lint/versions.conf. Exit status: 0 clean, 1 findings,
# 2 usage or setup error.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash; do
    if [[ -x "${b}" ]]; then exec "${b}" "$0" "$@"; fi
  done
  echo "lint: bash 4.4 or newer is required" >&2
  exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=versions.conf
. "${HERE}/versions.conf"

LINT_SET=(files shellcheck tests import-lock dependabot actionlint hadolint links ty)
EXTRA_SET=(compose haproxy promtool helm private)
ALL_CHECKS=("${LINT_SET[@]}" "${EXTRA_SET[@]}")
SEP=$'\037'

LINT_REMOTE="${LINT_REMOTE:-}"
LINT_CONTAINERS="${LINT_CONTAINERS:-0}"
LINT_SERIAL="${LINT_SERIAL:-0}"
LINT_APPARMOR_PROFILE="${LINT_APPARMOR_PROFILE:-}"

MODE="" BASE="" HEADREF="HEAD" REFTREE="" ONLY="" SKIP="" FIX=0 STRICT=0 VERBOSE=0
ORIG_ARGS=("$@")

die() { echo "lint: $*" >&2; exit 2; }
usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//' ; }

list_checks() {
  cat <<'LIST'
check        CI step (Lint job unless noted)
files        tools/check-repo-files.sh: no denied, empty, binary, oversized or symlinked files
shellcheck   shellcheck, pinned image, files from tools/list-shell-files.sh logic
tests        Tool regression tests (make tests)
import-lock  Imported files match import.lock (make import-lock)
dependabot   .github/dependabot.yml lists every directory with images, a Dockerfile or an npm manifest
actionlint   actionlint (make actionlint), always in its pinned image
hadolint     hadolint (make hadolint)
links        Markdown links (make links), lychee offline with fragments
ty           ty (pinned version) on tracked Python files
compose      Compose config job: tools/check-compose.sh
haproxy      Compose config job: tools/check-haproxy.sh and tools/check-cache-rules.sh
promtool     Alert rules job: promtool checks and rule asset checks
helm         Helm job: tools/check-helm.sh
private      Publication job: tools/check-private.sh (set RUSTFS_HA_POLICY for local terms)
LIST
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all) MODE=all; shift ;;
    --staged) MODE=staged; shift ;;
    --changed) MODE=changed; BASE="${2:?--changed needs a base ref}"; shift 2 ;;
    --head) HEADREF="${2:?--head needs a ref}"; shift 2 ;;
    --ref) REFTREE="${2:?--ref needs a ref}"; shift 2 ;;
    --only) ONLY="${2:?--only needs a list}"; shift 2 ;;
    --skip) SKIP="${2:?--skip needs a list}"; shift 2 ;;
    --fix) FIX=1; shift ;;
    --strict) STRICT=1; shift ;;
    --list) list_checks; exit 0 ;;
    -v|--verbose) VERBOSE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done
[[ -n "${MODE}" ]] || die "give one of --all, --staged, --changed BASE (try --help)"

REPO="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not inside a git work tree"

expand_list() { # group names and check names to check names
  local item
  IFS=',' read -r -a items <<<"$1"
  for item in "${items[@]}"; do
    case "${item}" in
      lint) printf '%s\n' "${LINT_SET[@]}" ;;
      extra) printf '%s\n' "${EXTRA_SET[@]}" ;;
      all) printf '%s\n' "${ALL_CHECKS[@]}" ;;
      '') ;;
      *)
        local known=0 c
        for c in "${ALL_CHECKS[@]}"; do [[ "${c}" == "${item}" ]] && known=1; done
        [[ "${known}" -eq 1 ]] || die "unknown check: ${item}"
        printf '%s\n' "${item}"
        ;;
    esac
  done
}

SELECTED=()
want="$(expand_list "${ONLY:-all}")"
skip_list="$(expand_list "${SKIP}")"
for c in "${ALL_CHECKS[@]}"; do
  if grep -qx "${c}" <<<"${want}" && ! grep -qx "${c}" <<<"${skip_list}"; then SELECTED+=("${c}"); fi
done
[[ ${#SELECTED[@]} -gt 0 ]] || die "no checks selected"

# ---------------------------------------------------------------------------------------------
# Which files are in scope
# ---------------------------------------------------------------------------------------------
FILES=()
DELETIONS=0
case "${MODE}" in
  staged)
    while IFS= read -r -d '' f; do FILES+=("${f}"); done < <(git -C "${REPO}" diff --cached --name-only --no-renames -z --diff-filter=ACMR)
    [[ -z "$(git -C "${REPO}" diff --cached --name-only --no-renames --diff-filter=D)" ]] || DELETIONS=1
    ;;
  changed)
    if ! git -C "${REPO}" rev-parse -q --verify "${BASE}^{commit}" >/dev/null; then
      fallback=""
      for cand in origin/main origin/master origin/HEAD; do
        if git -C "${REPO}" rev-parse -q --verify "${cand}^{commit}" >/dev/null; then fallback="${cand}"; break; fi
      done
      if [[ -z "${fallback}" ]]; then
        echo "lint: base ${BASE} not found and no origin/main; checking the whole tree"
        MODE=all
        REFTREE="${HEADREF}"
      else
        echo "lint: base ${BASE} not found, using ${fallback}"
        BASE="${fallback}"
      fi
    fi
    if [[ "${MODE}" == changed ]]; then
      range="${BASE}...${HEADREF}"
      git -C "${REPO}" merge-base "${BASE}" "${HEADREF}" >/dev/null 2>&1 || range="${BASE}..${HEADREF}"
      while IFS= read -r -d '' f; do FILES+=("${f}"); done < <(git -C "${REPO}" diff --name-only --no-renames -z --diff-filter=ACMR "${range}")
      [[ -z "$(git -C "${REPO}" diff --name-only --no-renames --diff-filter=D "${range}")" ]] || DELETIONS=1
    fi
    ;;
esac

has_script() { [[ -e "${ROOT:-${REPO}}/$1" ]]; }
repo_scripts=0
has_script tools/check-private.sh && repo_scripts=1
if [[ "${MODE}" != all && ${#FILES[@]} -eq 0 ]]; then
  echo "lint: no files to check"
  exit 0
fi
if [[ "${MODE}" != all && "${repo_scripts}" -eq 0 ]]; then
  # Without repository scripts only per-file checks run: leave early when nothing is relevant.
  relevant=0
  for f in "${FILES[@]}"; do
    base="${f##*/}"
    case "${base}" in
      *.sh|*.bash|*.py|*.md|*.yml|*.yaml|Dockerfile*) relevant=1; break ;;
      *.*) ;;
      *) relevant=1; break ;;
    esac
  done
  if [[ "${relevant}" -eq 0 && "${DELETIONS}" -eq 0 ]]; then
    echo "lint: no relevant files"
    exit 0
  fi
fi

# ---------------------------------------------------------------------------------------------
# Work directories and the tree to lint
# ---------------------------------------------------------------------------------------------
OUT="$(mktemp -d "${TMPDIR:-/tmp}/lint-out.XXXXXX")"
SNAP=""
RROOT=""
cleanup() {
  rm -rf "${OUT}"
  if [[ -n "${SNAP}" ]]; then rm -rf "${SNAP}"; fi
  if [[ -n "${RROOT}" ]]; then
    case "${RROOT}" in
      /tmp/rustfsha-lint.*) ssh -o BatchMode=yes "${LINT_REMOTE}" "rm -rf '${RROOT}'" >/dev/null 2>&1 || true ;;
    esac
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

init_snapshot_repo() {
  git -C "${SNAP}" init -q
  git -C "${SNAP}" add -A -f . >/dev/null 2>&1
}

ROOT="${REPO}"
if [[ "${MODE}" == staged ]]; then
  SNAP="$(mktemp -d "${TMPDIR:-/tmp}/lint-tree.XXXXXX")"
  git -C "${REPO}" checkout-index -a -f --prefix="${SNAP}/"
  init_snapshot_repo
  ROOT="${SNAP}"
elif [[ "${MODE}" == changed ]]; then
  SNAP="$(mktemp -d "${TMPDIR:-/tmp}/lint-tree.XXXXXX")"
  git -C "${REPO}" archive "${HEADREF}" | tar -x -C "${SNAP}"
  init_snapshot_repo
  ROOT="${SNAP}"
elif [[ -n "${REFTREE}" ]]; then
  SNAP="$(mktemp -d "${TMPDIR:-/tmp}/lint-tree.XXXXXX")"
  git -C "${REPO}" archive "${REFTREE}" | tar -x -C "${SNAP}"
  init_snapshot_repo
  ROOT="${SNAP}"
fi

if [[ "${MODE}" == all ]]; then
  FILES=()
  while IFS= read -r -d '' f; do
    [[ -f "${ROOT}/${f}" ]] && FILES+=("${f}")
  done < <(git -C "${ROOT}" ls-files -z -co --exclude-standard)
fi

# Classify. Shell scripts follow tools/list-shell-files.sh: *.sh, or a sh or bash shebang.
SH=() PY=() MD=() DF=() WF=()
shebang_re='^#!.*[/ ](ba)?sh( |$)'
for f in "${FILES[@]}"; do
  base="${f##*/}"
  case "${f}" in
    .github/workflows/*.yml|.github/workflows/*.yaml) WF+=("${f}") ;;
  esac
  [[ "${base}" =~ ^Dockerfile ]] && DF+=("${f}")
  case "${f}" in *.py) PY+=("${f}") ;; esac
  case "${f}" in *.md) MD+=("${f}") ;; esac
  if [[ "${f}" == *.sh ]]; then
    SH+=("${f}")
  elif [[ "${f}" != *.md && "${f}" != *.py ]]; then
    first=""
    IFS= read -r first <"${ROOT}/${f}" 2>/dev/null || true
    if [[ "${first}" =~ ${shebang_re} ]]; then SH+=("${f}"); fi
  fi
done

files_match() { grep -Eq "$1" <<<"$(printf '%s\n' "${FILES[@]}")"; }

# ---------------------------------------------------------------------------------------------
# Tool plumbing
# ---------------------------------------------------------------------------------------------
img_ver() { local v="${!1}"; v="${v#*:}"; v="${v%%@*}"; echo "${v#v}"; }

native_ver_ok() { # native_ver_ok TOOL WANTED
  [[ "${LINT_CONTAINERS}" != 1 ]] || return 1
  command -v "$1" >/dev/null 2>&1 || return 1
  local got=""
  case "$1" in
    shellcheck) got="$(shellcheck --version 2>/dev/null | sed -n 's/^version: //p')" ;;
    hadolint) got="$(hadolint --version 2>/dev/null | awk '{print $NF}')" ;;
    ty) got="$(ty --version 2>/dev/null | awk '{print $2}')" ;;
  esac
  [[ "${got}" == "$2" ]]
}

TY=()
detect_ty() {
  TY=()
  [[ "${LINT_CONTAINERS}" != 1 ]] || return 0
  if native_ver_ok ty "${TY_VERSION}"; then TY=(ty)
  elif command -v uvx >/dev/null 2>&1; then TY=(uvx --quiet "ty@${TY_VERSION}")
  elif command -v pipx >/dev/null 2>&1; then TY=(pipx run "ty==${TY_VERSION}")
  fi
}

DOCKER_OK=""
docker_ok() {
  if [[ -z "${DOCKER_OK}" ]]; then
    if [[ -n "${LINT_REMOTE}" ]]; then
      if rsh_quiet 'command -v docker >/dev/null && docker info >/dev/null 2>&1'; then DOCKER_OK=1; else DOCKER_OK=0; fi
    else
      if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then DOCKER_OK=1; else DOCKER_OK=0; fi
    fi
  fi
  [[ "${DOCKER_OK}" == 1 ]]
}

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
rsh() { ssh "${SSH_OPTS[@]}" "${LINT_REMOTE}" bash -s; }
rsh_quiet() { printf '%s\n' "$1" | rsh >/dev/null 2>&1; }

remote_prepare() {
  RROOT="$(ssh "${SSH_OPTS[@]}" "${LINT_REMOTE}" 'mktemp -d /tmp/rustfsha-lint.XXXXXX')" || die "cannot reach ${LINT_REMOTE}"
  case "${RROOT}" in /tmp/rustfsha-lint.*) ;; *) RROOT=""; die "unexpected remote scratch path" ;; esac
  # The images run as an unprivileged user, so the directory must be readable by others.
  # shellcheck disable=SC2029  # RROOT is meant to expand here
  ssh "${SSH_OPTS[@]}" "${LINT_REMOTE}" "chmod 755 '${RROOT}'"
  git -C "${ROOT}" ls-files -z -co --exclude-standard |
    rsync -a --ignore-missing-args --from0 --files-from=- -e "ssh ${SSH_OPTS[*]}" "${ROOT}/" "${LINT_REMOTE}:${RROOT}/" >/dev/null ||
    die "rsync to ${LINT_REMOTE} failed"
  # Use the hardened profile when the host has it loaded; otherwise Docker's default stays.
  if [[ -z "${LINT_APPARMOR_PROFILE}" ]] && rsh_quiet 'grep -q "^rustfs-hardening-default " /sys/kernel/security/apparmor/profiles'; then
    LINT_APPARMOR_PROFILE=rustfs-hardening-default
  fi
  printf 'cd %q && git init -q && git add -A -f . >/dev/null 2>&1\n' "${RROOT}" | rsh
}

# ctr [--entrypoint E] [--docker-arg A] IMAGE ARGS...: run a pinned image on the tree, read-only.
ctr() {
  local ep=()
  while [[ "$1" == --entrypoint || "$1" == --docker-arg ]]; do
    if [[ "$1" == --entrypoint ]]; then ep+=(--entrypoint "$2"); else ep+=("$2"); fi
    shift 2
  done
  local image="$1"; shift
  if [[ -n "${LINT_REMOTE}" ]]; then
    local cmd
    cmd="$(printf '%q ' docker run --rm -v "${RROOT}:/repo:ro" -w /repo "${ep[@]}" "${image}" "$@")"
    printf '%s\n' "${cmd}" | rsh
  else
    docker run --rm -v "${ROOT}:/repo:ro" -w /repo "${ep[@]}" "${image}" "$@"
  fi
}

# heavy SCRIPT: run a shell snippet in the tree, on the remote host when LINT_REMOTE is set.
heavy() {
  if [[ -n "${LINT_REMOTE}" ]]; then
    { printf 'cd %q\n' "${RROOT}"; printf '%s\n' "$1"; } | rsh
  else
    (cd "${ROOT}" && bash -c "$1")
  fi
}

heavy_has() { # heavy_has COMMAND: is it available where heavy runs?
  if [[ -n "${LINT_REMOTE}" ]]; then rsh_quiet "command -v $1"; else command -v "$1" >/dev/null 2>&1; fi
}

# ---------------------------------------------------------------------------------------------
# Checks. Each check_X writes its output to stdout and stderr and returns the tool's status;
# return 77 means it could not run, with the reason on stdout.
# ---------------------------------------------------------------------------------------------
applies() {
  case "$1" in
    files) has_script tools/check-repo-files.sh ;;
    shellcheck) [[ ${#SH[@]} -gt 0 ]] ;;
    tests) has_script tools/tests/test-import-layer.sh && { [[ "${MODE}" == all ]] || files_match '^tools/(import-layer\.sh|import/|tests/|lib/|check-repo-files\.sh|policy\.tsv)'; } ;;
    import-lock) has_script tools/check-import-lock.sh ;;
    dependabot) has_script tools/check-dependabot.sh && { [[ "${MODE}" == all ]] || files_match '(^\.github/dependabot\.yml$|Dockerfile|\.ya?ml$|package\.json$|requirements.*\.txt$|pyproject\.toml$)'; } ;;
    actionlint) [[ "${MODE}" == all || ${#WF[@]} -gt 0 ]] && [[ -d "${ROOT}/.github/workflows" ]] ;;
    hadolint) [[ ${#DF[@]} -gt 0 ]] ;;
    links) [[ ${#MD[@]} -gt 0 ]] ;;
    ty) [[ ${#PY[@]} -gt 0 ]] ;;
    compose) has_script tools/check-compose.sh && { [[ "${MODE}" == all ]] || files_match 'compose|stacks\.sh|check-compose|haproxy|^deploy/.*\.env'; } ;;
    haproxy) has_script tools/check-haproxy.sh && { [[ "${MODE}" == all ]] || if [[ "${MODE}" == staged ]]; then files_match 'haproxy|stacks\.sh|check-cache-rules'; else files_match 'haproxy|compose|stacks\.sh|check-cache-rules'; fi; } ;;
    promtool) has_script deploy/observability/scripts/promtool.sh && { [[ "${MODE}" == all ]] || files_match '^(deploy/(observability|mitigations|two-site)/|helm/)'; } ;;
    helm) has_script tools/check-helm.sh && { [[ "${MODE}" == all ]] || files_match '^(helm/|tools/check-helm)'; } ;;
    private) has_script tools/check-private.sh ;;
  esac
}

needs_container() {
  case "$1" in
    shellcheck) ! native_ver_ok shellcheck "$(img_ver SHELLCHECK_IMAGE)" ;;
    hadolint) ! native_ver_ok hadolint "$(img_ver HADOLINT_IMAGE)" ;;
    ty) [[ ${#TY[@]} -eq 0 ]] ;;
    actionlint|links|compose|haproxy|promtool) true ;;
    *) false ;;
  esac
}

check_shellcheck() {
  if native_ver_ok shellcheck "$(img_ver SHELLCHECK_IMAGE)"; then
    (cd "${ROOT}" && shellcheck -f gcc "${SH[@]}")
  else
    docker_ok || { echo "docker is not available for the pinned shellcheck image"; return 77; }
    ctr "${SHELLCHECK_IMAGE}" -f gcc "${SH[@]}"
  fi
}

check_files() { (cd "${ROOT}" && tools/check-repo-files.sh); }
check_tests() { heavy "tools/tests/test-import-layer.sh" && heavy "tools/tests/test-check-repo-files.sh"; }
check_import_lock() { (cd "${ROOT}" && tools/check-import-lock.sh); }
check_dependabot() { (cd "${ROOT}" && tools/check-dependabot.sh); }

check_actionlint() {
  docker_ok || { echo "docker is not available for the pinned actionlint image"; return 77; }
  if [[ "${MODE}" == all ]]; then ctr "${ACTIONLINT_IMAGE}"; else ctr "${ACTIONLINT_IMAGE}" "${WF[@]}"; fi
}

check_hadolint() {
  if native_ver_ok hadolint "$(img_ver HADOLINT_IMAGE)"; then
    (cd "${ROOT}" && hadolint --no-color "${DF[@]}")
  else
    docker_ok || { echo "docker is not available for the pinned hadolint image"; return 77; }
    ctr "${HADOLINT_IMAGE}" hadolint --no-color "${DF[@]}"
  fi
}

check_links() {
  docker_ok || { echo "docker is not available for the pinned lychee image"; return 77; }
  local targets=("${MD[@]}")
  if [[ "${MODE}" == all || "${DELETIONS}" -eq 1 ]]; then targets=('./**/*.md'); fi
  # LINT_APPARMOR_PROFILE names an AppArmor profile for the container; empty means Docker's default.
  local extra=()
  if [[ -n "${LINT_APPARMOR_PROFILE}" ]]; then extra=(--docker-arg --security-opt --docker-arg "apparmor=${LINT_APPARMOR_PROFILE}"); fi
  ctr "${extra[@]}" "${LYCHEE_IMAGE}" --offline --no-progress --include-fragments --root-dir /repo "${targets[@]}"
}

check_ty() {
  if [[ ${#TY[@]} -gt 0 ]]; then
    (cd "${ROOT}" && "${TY[@]}" check --output-format concise "${PY[@]}")
  else
    docker_ok || { echo "no ty ${TY_VERSION} (ty, uvx, pipx) and no docker for the pinned python image"; return 77; }
    # shellcheck disable=SC2016  # the snippet is meant to be expanded by the container shell
    ctr --entrypoint sh "${PYTHON_IMAGE}" -c 'v="$1"; shift; pip install -q --disable-pip-version-check --root-user-action=ignore "ty==${v}" >/dev/null && exec ty check --output-format concise "$@"' sh "${TY_VERSION}" "${PY[@]}"
  fi
}

check_compose() {
  heavy_has docker || { echo "docker is not available"; return 77; }
  heavy "tools/check-compose.sh"
}

check_haproxy() {
  heavy_has docker || { echo "docker is not available"; return 77; }
  heavy_has jq || { echo "jq is not available"; return 77; }
  heavy "tools/check-haproxy.sh && tools/check-cache-rules.sh && tools/check-cache-rules.sh --self-test"
}

check_promtool() {
  heavy_has docker || { echo "docker is not available"; return 77; }
  heavy_has helm || { echo "helm is not available"; return 77; }
  heavy "export PROMETHEUS_IMAGE='${PROMETHEUS_IMAGE}'
root=\$PWD
export PATH=\"\$root/tools/ci/bin:\$PATH\"
(cd deploy/observability && scripts/promtool.sh check rules rules/rustfs-ha-alerts.yml)
(cd deploy/observability && scripts/promtool.sh test rules tests/ha-alerts.test.yml)
python3 -I deploy/observability/scripts/gen_helm_rule.py --check
python3 -I deploy/observability/scripts/check_ha_assets.py
mit=\"\$root/deploy/mitigations/alerts\"
docker run --rm --user \"\$(id -u):\$(id -g)\" --entrypoint promtool -v \"\$mit:/r:ro\" \"\$PROMETHEUS_IMAGE\" check rules /r/rustfs-ha-mitigations.rules.yml
docker run --rm --user \"\$(id -u):\$(id -g)\" --entrypoint promtool -v \"\$mit:/r:ro\" \"\$PROMETHEUS_IMAGE\" test rules /r/rustfs-ha-mitigations.test.yml
docker run --rm --user \"\$(id -u):\$(id -g)\" --entrypoint promtool -v \"\$root/deploy/two-site/monitoring:/r:ro\" \"\$PROMETHEUS_IMAGE\" check rules /r/replication-alerts.yml
HELM_PLUGINS=/nonexistent deploy/observability/scripts/test-helm-rule.sh
if [ -f deploy/observability/preflight/tests/run.sh ]; then bash deploy/observability/preflight/tests/run.sh; fi"
}

check_helm() {
  heavy_has helm || { echo "helm is not available"; return 77; }
  heavy_has yq || { echo "yq (mikefarah, v4) is not available"; return 77; }
  heavy "tools/check-helm.sh"
}

check_private() { (cd "${ROOT}" && tools/check-private.sh && { [[ ! -x tools/check-branch-names.sh ]] || tools/check-branch-names.sh; }); }

# ---------------------------------------------------------------------------------------------
# Normalizers: raw output to "tool SEP file SEP line SEP rule SEP message" lines
# ---------------------------------------------------------------------------------------------
norm_sed() { # norm_sed TOOL REGEX REPLACEMENT-WITH-FIELDS
  sed -E -n "s/$2/$1${SEP}$3/p"
}

norm_generic() { # norm_generic TOOL RC
  awk -v t="$1" -v rc="$2" -v sep="${SEP}" '
    function out(f, l, r, m) { printf "%s%s%s%s%s%s%s%s%s\n", t, sep, f, sep, l, sep, r, sep, m; n++ }
    { raw[NR] = $0 }
    /^(ok|skip|OK|SKIP)[ :]/ { next }
    /^check-private: / { next }
    /^(time=|level=|WARN|Warning)/ { next }
    /^FAIL / { out("-", "", "fail", substr($0, 6)); fail = 1; next }
    /^[ \t]+[^ \t]/ && fail { m = $0; sub(/^[ \t]+/, "", m); out("-", "", "", m); next }
    { fail = 0 }
    match($0, /^[^ :=]+:[0-9]+: /) {
      head = substr($0, 1, RLENGTH - 2); split(head, p, ":")
      out(p[1], p[2], "", substr($0, RLENGTH + 1)); next
    }
    match($0, /^[^ :=]+: /) { out(substr($0, 1, RLENGTH - 2), "", "", substr($0, RLENGTH + 1)); next }
    /[Ee]rror|ERROR|FAIL|failed|not found/ { out("-", "", "", $0) }
    END {
      if (n == 0 && rc != 0) {
        s = NR > 6 ? NR - 5 : 1
        for (i = s; i <= NR; i++) if (raw[i] != "") out("-", "", "exit " rc, raw[i])
      }
    }'
}

norm_links() {
  awk -v sep="${SEP}" '
    /^\[.*\]:$/ { file = substr($0, 2, length($0) - 3); next }
    /^\[ERROR\] / {
      s = substr($0, 9)
      i = index(s, " (at ")
      url = substr(s, 1, i - 1)
      rest = substr(s, i + 5)
      j = index(rest, ")")
      pos = substr(rest, 1, j - 1); split(pos, q, ":")
      k = index(rest, " | ")
      msg = substr(rest, k + 3)
      sub(/^file:\/\/\/repo\//, "", url)
      printf "links%s%s%s%s%sbroken-link%s%s: %s\n", sep, file, sep, q[1], sep, sep, url, msg
    }'
}

normalize() { # normalize CHECK RC
  local c="$1" rc="$2" raw="${OUT}/$1.raw"
  case "${c}" in
    shellcheck) norm_sed shellcheck '^([^:]+):([0-9]+):[0-9]+: [a-z]+: (.*) \[(SC[0-9]+)\]$' "\\1${SEP}\\2${SEP}\\4${SEP}\\3" <"${raw}" ;;
    ty) norm_sed ty '^([^:]+):([0-9]+):[0-9]+: [a-z]+\[([a-z0-9-]+)\] (.*)$' "\\1${SEP}\\2${SEP}\\3${SEP}\\4" <"${raw}" ;;
    hadolint) norm_sed hadolint '^([^: ]+):([0-9]+) ([A-Z]+[0-9]+) [a-z]+: (.*)$' "\\1${SEP}\\2${SEP}\\3${SEP}\\4" <"${raw}" ;;
    actionlint) norm_sed actionlint '^([^:]+):([0-9]+):[0-9]+: (.*) \[([a-z0-9-]+)\]$' "\\1${SEP}\\2${SEP}\\4${SEP}\\3" <"${raw}" ;;
    links) norm_links <"${raw}" ;;
    *) norm_generic "${c}" "${rc}" <"${raw}" ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# --fix: apply shellcheck's own suggestions to the work tree
# ---------------------------------------------------------------------------------------------
fix_shell() {
  [[ ${#SH[@]} -gt 0 ]] || { echo "lint: --fix: no shell files in scope"; return 0; }
  local todo=() f
  for f in "${SH[@]}"; do
    if git -C "${REPO}" diff --quiet -- "${f}" 2>/dev/null; then todo+=("${f}"); else echo "lint: --fix: skipping ${f} (it has changes that are not staged)"; fi
  done
  [[ ${#todo[@]} -gt 0 ]] || return 0
  local patch="${OUT}/fix.patch"
  if native_ver_ok shellcheck "$(img_ver SHELLCHECK_IMAGE)"; then
    (cd "${ROOT}" && shellcheck -f diff "${todo[@]}") >"${patch}" || true
  else
    docker_ok || die "--fix needs shellcheck $(img_ver SHELLCHECK_IMAGE) or docker"
    ctr "${SHELLCHECK_IMAGE}" -f diff "${todo[@]}" >"${patch}" || true
  fi
  if [[ -s "${patch}" ]]; then
    git -C "${REPO}" apply -p1 --whitespace=nowarn <"${patch}" || die "--fix: the suggested patch does not apply"
    echo "lint: --fix: shellcheck suggestions applied:"
    git -C "${REPO}" diff --stat -- "${todo[@]}" | sed 's/^/  /'
    return 1
  fi
  echo "lint: --fix: nothing to apply"
}

# ---------------------------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------------------------
detect_ty
if [[ "${FIX}" -eq 1 ]]; then
  if ! fix_shell; then
    if [[ "${MODE}" == all && -z "${REFTREE}" ]]; then
      echo "lint: running the checks again"
      rest=()
      for a in "${ORIG_ARGS[@]}"; do [[ "${a}" == --fix ]] || rest+=("${a}"); done
      exec "${BASH_SOURCE[0]}" "${rest[@]}"
    fi
    echo "lint: stage the changed files and run again"
    exit 1
  fi
fi

RUN=()
need_remote=0
need_docker_probe=0
for c in "${SELECTED[@]}"; do
  if applies "${c}"; then
    RUN+=("${c}")
    if needs_container "${c}"; then need_docker_probe=1; fi
    case "${c}" in tests|compose|haproxy|promtool|helm|actionlint|links) need_remote=1 ;; shellcheck|hadolint|ty) needs_container "${c}" && need_remote=1 ;; esac
  fi
done

if [[ -n "${LINT_REMOTE}" && "${need_remote}" -eq 1 ]]; then
  remote_prepare
fi
if [[ "${need_docker_probe}" -eq 1 ]]; then docker_ok || true; fi

run_one() {
  local c="$1" fn rc=0 t0 t1
  fn="check_${c//-/_}"
  t0="${EPOCHREALTIME}"
  "${fn}" >"${OUT}/${c}.raw" 2>&1 || rc=$?
  t1="${EPOCHREALTIME}"
  echo "${rc}" >"${OUT}/${c}.rc"
  awk -v a="${t0}" -v b="${t1}" 'BEGIN { printf "%.1f\n", b - a }' >"${OUT}/${c}.time"
}

pids=()
for c in "${RUN[@]}"; do
  if [[ "${LINT_SERIAL}" == 1 ]]; then run_one "${c}"; else run_one "${c}" & pids+=($!); fi
done
for p in "${pids[@]}"; do wait "${p}" || true; done

fail=0
summary=()
total_findings=0
for c in "${SELECTED[@]}"; do
  if [[ ! -e "${OUT}/${c}.rc" ]]; then
    if [[ "${VERBOSE}" -eq 1 ]]; then summary+=("$(printf '  %-12s %-5s %s' "${c}" "-" "nothing to check")"); fi
    continue
  fi
  rc="$(cat "${OUT}/${c}.rc")"
  t="$(cat "${OUT}/${c}.time")"
  if [[ "${rc}" -eq 77 ]]; then
    reason="$(head -n 1 "${OUT}/${c}.raw")"
    if [[ "${STRICT}" -eq 1 ]]; then
      echo "${c}  -  cannot run: ${reason}"
      summary+=("$(printf '  %-12s %-5s %s' "${c}" "FAIL" "cannot run: ${reason}")")
      fail=1
    else
      summary+=("$(printf '  %-12s %-5s %s' "${c}" "SKIP" "${reason}")")
    fi
    continue
  fi
  # Findings a tool prints without failing (hadolint warnings under failure-threshold) are not findings.
  if [[ "${rc}" -eq 0 ]]; then : >"${OUT}/${c}.tsv"; else normalize "${c}" "${rc}" >"${OUT}/${c}.tsv"; fi
  if [[ "${rc}" -ne 0 && ! -s "${OUT}/${c}.tsv" ]]; then norm_generic "${c}" "${rc}" <"${OUT}/${c}.raw" >"${OUT}/${c}.tsv"; fi
  n="$(wc -l <"${OUT}/${c}.tsv" | tr -d ' ')"
  if [[ "${n}" -gt 0 || "${rc}" -ne 0 ]]; then
    awk -F "${SEP}" -v gha="${GITHUB_ACTIONS:-}" '{
      loc = $2; if ($3 != "") loc = loc ":" $3
      rule = $4 == "" ? "-" : $4
      printf "%-11s %s  [%s]  %s\n", $1, loc, rule, $5
      if (gha == "true" && $2 != "-") {
        gsub(/%/, "%25", $5)
        printf "::error file=%s,line=%s,title=%s %s::%s\n", $2, ($3 == "" ? 1 : $3), $1, rule, $5
      }
    }' "${OUT}/${c}.tsv"
    fail=1
    total_findings=$((total_findings + n))
    summary+=("$(printf '  %-12s %-5s %s finding(s), %ss' "${c}" "FAIL" "${n}" "${t}")")
  else
    summary+=("$(printf '  %-12s %-5s %ss' "${c}" "ok" "${t}")")
  fi
  if [[ "${VERBOSE}" -eq 1 ]]; then sed 's/^/    | /' "${OUT}/${c}.raw"; fi
done

echo
echo "lint summary (${MODE}${BASE:+ ${BASE}})"
printf '%s\n' "${summary[@]}"
if [[ "${fail}" -ne 0 ]]; then
  echo "lint: FAILED (${total_findings} finding(s))"
  exit 1
fi
echo "lint: ok"
