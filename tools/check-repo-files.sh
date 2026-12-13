#!/usr/bin/env bash
# Keep files out of the repository that it does not need. The repository is a layer of compose files,
# scripts, configs and docs around the official RustFS image: it has no source to build, so build
# inputs and outputs of other projects, caches, editor and OS files, archives and local files have no
# place in it. Each tracked file is checked against these rules:
#
#   deny     the path or the file name matches a "deny" glob in tools/policy.tsv (the same list the
#            import uses, so a file the import would refuse cannot be committed by hand either)
#   symlink  symbolic links and submodules (the layer is copied with git archive and rsync)
#   empty    zero-byte files, except .gitkeep
#   binary   files with a NUL byte in the first 8 KiB; the docs images are SVG text, and nothing else
#            in the layer is binary
#   size     files larger than MAX_KIB (default 1024); test fixtures that need more go in SIZE_OK
#
#   tools/check-repo-files.sh            check the files git tracks in the repository of this script
#   tools/check-repo-files.sh FILE ...   check only these files (paths relative to the repository)
#
# tools/lint/run.sh runs it as the "files" check: in the pre-commit hook, the pre-push hook and the
# CI Lint job. Exit status: 0 clean, 1 findings, 2 setup error.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "${here}/.." && pwd)"
policy="${here}/policy.tsv"
MAX_KIB="${MAX_KIB:-1024}"

# path|reason: files allowed above MAX_KIB.
SIZE_OK=()

[[ -r "${policy}" ]] || { echo "check-repo-files: ${policy} is missing" >&2; exit 2; }
cd "${repo}"

deny_globs=()
while IFS=$'\t' read -r kind glob _; do
  [[ "${kind}" == deny && -n "${glob}" ]] && deny_globs+=("${glob}")
done < <(grep -v -E '^[[:space:]]*(#|$)' "${policy}" || true)
[[ ${#deny_globs[@]} -gt 0 ]] || { echo "check-repo-files: no deny rows in ${policy}" >&2; exit 2; }

denied() { # denied PATH: print the first glob that matches the path or the file name
  local p="$1" g base="${1##*/}"
  for g in "${deny_globs[@]}"; do
    # shellcheck disable=SC2053  # the glob is meant to match as a pattern
    if [[ "${p}" == ${g} || "${base}" == ${g} ]]; then
      echo "${g}"
      return 0
    fi
  done
  return 1
}

size_ok() {
  local e
  for e in "${SIZE_OK[@]+"${SIZE_OK[@]}"}"; do [[ "${e%%|*}" == "$1" ]] && return 0; done
  return 1
}

# mode<TAB>path for every file to check; the mode comes from the index.
entries=()
if [[ $# -gt 0 ]]; then
  for f in "$@"; do
    m="$(git ls-files -s -- "${f}" | awk '{print $1}' | head -n 1)"
    entries+=("${m:-100644}"$'\t'"${f}")
  done
else
  while IFS= read -r -d '' line; do
    entries+=("${line%% *}"$'\t'"${line#*$'\t'}")
  done < <(git ls-files -s -z)
fi

fails=0
fail() { echo "FAIL $1: $2"; fails=$((fails + 1)); }

for e in "${entries[@]}"; do
  mode="${e%%$'\t'*}"
  f="${e#*$'\t'}"
  if g="$(denied "${f}")"; then
    fail "${f}" "matches deny glob '${g}' in tools/policy.tsv"
    continue
  fi
  case "${mode}" in
    120000) fail "${f}" "symbolic link"; continue ;;
    160000) fail "${f}" "submodule"; continue ;;
  esac
  [[ -f "${f}" ]] || continue
  if [[ ! -s "${f}" ]]; then
    [[ "${f##*/}" == .gitkeep ]] || fail "${f}" "empty file"
    continue
  fi
  if [[ "$(head -c 8192 "${f}" | LC_ALL=C tr -dc '\000' | wc -c)" -gt 0 ]]; then
    fail "${f}" "binary file"
    continue
  fi
  kib=$(( ($(wc -c <"${f}") + 1023) / 1024 ))
  if (( kib > MAX_KIB )) && ! size_ok "${f}"; then
    fail "${f}" "${kib} KiB, above the ${MAX_KIB} KiB limit (add it to SIZE_OK with a reason if it must stay)"
  fi
done

if [[ "${fails}" -gt 0 ]]; then
  echo "check-repo-files: ${fails} file(s) do not belong in the repository"
  echo "  Remove them with: git rm --cached <file>  (and add a .gitignore rule if they are generated)"
  exit 1
fi
echo "check-repo-files: ${#entries[@]} files ok"
