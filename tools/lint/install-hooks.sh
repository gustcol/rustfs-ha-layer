#!/usr/bin/env bash
# Install the git hooks that call the lint gate. No Python package is needed: the hooks are small
# shell scripts written into the clone's hooks directory. Running it again is safe.
#
#   tools/lint/install-hooks.sh                      install pre-commit, commit-msg and pre-push
#   tools/lint/install-hooks.sh --status             show what is installed
#   tools/lint/install-hooks.sh --uninstall          remove them (and put back any hook that was there before)
#   tools/lint/install-hooks.sh --pre-commit-framework
#                                                    use the pre-commit package with .pre-commit-config.yaml
#                                                    instead (only if the package is installed)
#   tools/lint/install-hooks.sh --component REPO     install into another clone, using a copy of the checker
#                                                    kept outside that clone (see --share); nothing in that
#                                                    clone's tracked tree changes
#   tools/lint/install-hooks.sh --component REPO --uninstall
#
#   --share DIR   where --component keeps the checker copy
#                 (default: ${XDG_DATA_HOME:-~/.local/share}/rustfs-ha-lint)
#
# A hook that already exists and was not written by this script is kept as NAME.pre-lint and run
# first. In an emergency a commit or push can skip the hooks with --no-verify; CI still runs the
# same checks.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MARK="# lint-hook: written by install-hooks.sh, remove with --uninstall"
ACTION=install
FRAMEWORK=0
COMPONENT=""
SHARE="${XDG_DATA_HOME:-${HOME}/.local/share}/rustfs-ha-lint"

die() { echo "install-hooks: $*" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --uninstall) ACTION=uninstall; shift ;;
    --status) ACTION=status; shift ;;
    --pre-commit-framework) FRAMEWORK=1; shift ;;
    --component) COMPONENT="${2:?--component needs a repository path}"; shift 2 ;;
    --share) SHARE="${2:?--share needs a directory}"; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

target_repo="${COMPONENT:-$(git rev-parse --show-toplevel 2>/dev/null)}" || die "not inside a git work tree"
[[ -d "${target_repo}" ]] || die "no such directory: ${target_repo}"
git -C "${target_repo}" rev-parse --git-dir >/dev/null 2>&1 || die "${target_repo} is not a git repository"

hooks_dir="$(git -C "${target_repo}" config --get core.hooksPath || true)"
if [[ -n "${hooks_dir}" ]]; then
  case "${hooks_dir}" in /*) ;; *) hooks_dir="${target_repo}/${hooks_dir}" ;; esac
  echo "install-hooks: core.hooksPath is set, using ${hooks_dir}"
else
  # The hooks directory is shared by every worktree of the clone.
  hooks_dir="$(git -C "${target_repo}" rev-parse --git-path hooks)"
  case "${hooks_dir}" in /*) ;; *) hooks_dir="${target_repo}/${hooks_dir}" ;; esac
fi

ours() { [[ -f "$1" ]] && grep -qF "${MARK}" "$1"; }

# write_shim NAME BODY: write the hook, keeping a foreign hook as NAME.pre-lint.
write_shim() {
  local name="$1" body="$2" path="${hooks_dir}/$1"
  mkdir -p "${hooks_dir}"
  if [[ -f "${path}" ]] && ! ours "${path}"; then
    if [[ -e "${path}.pre-lint" ]]; then die "${path} and ${path}.pre-lint both exist; move one away first"; fi
    mv "${path}" "${path}.pre-lint"
    echo "install-hooks: kept the existing ${name} hook as ${name}.pre-lint"
  fi
  {
    printf '#!/bin/sh\n%s\n' "${MARK}"
    # shellcheck disable=SC2016  # the hook expands these when it runs
    printf 'if [ -x "$0.pre-lint" ]; then "$0.pre-lint" "$@" || exit $?; fi\n'
    printf '%s\n' "${body}"
  } >"${path}.new"
  chmod +x "${path}.new"
  mv "${path}.new" "${path}"
  echo "install-hooks: ${name} hook installed"
}

remove_shim() {
  local name="$1" path="${hooks_dir}/$1"
  if ours "${path}"; then
    rm -f "${path}"
    if [[ -e "${path}.pre-lint" ]]; then mv "${path}.pre-lint" "${path}"; echo "install-hooks: ${name} hook removed, previous hook restored"; else echo "install-hooks: ${name} hook removed"; fi
  elif [[ -e "${path}" ]]; then
    echo "install-hooks: ${name}: not ours, left alone"
  fi
}

hint='echo "Skip the hooks in an emergency with --no-verify. CI runs the same checks." >&2'

if [[ "${ACTION}" == status ]]; then
  for n in pre-commit commit-msg pre-push; do
    if ours "${hooks_dir}/${n}"; then echo "${n}: installed"; elif [[ -e "${hooks_dir}/${n}" ]]; then echo "${n}: another hook"; else echo "${n}: not installed"; fi
  done
  exit 0
fi

if [[ "${ACTION}" == uninstall ]]; then
  for n in pre-commit commit-msg pre-push; do remove_shim "${n}"; done
  if [[ -n "${COMPONENT}" && -d "${SHARE}" ]]; then rm -rf "${SHARE}"; echo "install-hooks: removed ${SHARE}"; fi
  if [[ "${FRAMEWORK}" -eq 1 ]] && command -v pre-commit >/dev/null 2>&1; then
    (cd "${target_repo}" && pre-commit uninstall -t pre-commit -t commit-msg -t pre-push) || true
  fi
  exit 0
fi

if [[ "${FRAMEWORK}" -eq 1 ]]; then
  command -v pre-commit >/dev/null 2>&1 || die "the pre-commit package is not installed; run without --pre-commit-framework"
  [[ -f "${target_repo}/.pre-commit-config.yaml" ]] || die "no .pre-commit-config.yaml in ${target_repo}"
  for n in pre-commit commit-msg pre-push; do remove_shim "${n}"; done
  (cd "${target_repo}" && pre-commit install -t pre-commit -t commit-msg -t pre-push)
  exit 0
fi

if [[ -n "${COMPONENT}" ]]; then
  # A copy of the checker outside the clone: the hooks point at it, nothing is added to the tree.
  mkdir -p "${SHARE}"
  for f in run.sh versions.conf commit-msg-check.sh; do cp "${HERE}/${f}" "${SHARE}/${f}.new"; mv "${SHARE}/${f}.new" "${SHARE}/${f}"; done
  chmod +x "${SHARE}/run.sh" "${SHARE}/commit-msg-check.sh"
  q_run="$(printf '%q' "${SHARE}/run.sh")"
  q_msg="$(printf '%q' "${SHARE}/commit-msg-check.sh")"
  write_shim pre-commit "[ -x ${q_run} ] || exit 0
${q_run} --staged --only shellcheck,ty,hadolint,links || { ${hint}; exit 1; }"
  write_shim commit-msg "[ -x ${q_msg} ] || exit 0
${q_msg} \"\$1\" || { ${hint}; exit 1; }"
  echo "install-hooks: checker copy in ${SHARE}"
  exit 0
fi

write_shim pre-commit "top=\$(git rev-parse --show-toplevel) || exit 0
[ -x \"\$top/tools/lint/run.sh\" ] || exit 0
\"\$top/tools/lint/run.sh\" --staged || { ${hint}; exit 1; }"

write_shim commit-msg "top=\$(git rev-parse --show-toplevel) || exit 0
[ -x \"\$top/tools/lint/commit-msg-check.sh\" ] || exit 0
\"\$top/tools/lint/commit-msg-check.sh\" \"\$1\" || { ${hint}; exit 1; }"

write_shim pre-push "top=\$(git rev-parse --show-toplevel) || exit 0
[ -x \"\$top/tools/lint/run.sh\" ] || exit 0
remote=\$1
status=0
while read -r lref lsha rref rsha; do
  case \"\$rref\" in refs/heads/*) ;; *) continue ;; esac
  case \"\$lsha\" in *[!0]*) ;; *) continue ;; esac
  base=\"\$remote/\${rref#refs/heads/}\"
  git rev-parse -q --verify \"\$base^{commit}\" >/dev/null 2>&1 || base=\"\$remote/main\"
  \"\$top/tools/lint/run.sh\" --changed \"\$base\" --head \"\$lsha\" || { ${hint}; status=1; }
done
exit \$status"
