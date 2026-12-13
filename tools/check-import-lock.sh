#!/usr/bin/env bash
# Check that the imported files are exactly what tools/import/import.lock records.
#
#   tools/check-import-lock.sh            every "file" row: the destination exists and its sha256
#                                         matches the lock (a hand edit or a stale file fails)
#   tools/check-import-lock.sh --replay   also re-run the import of the git sources as a dry run, each
#                                         pinned to the commit in the lock, and fail unless it would
#                                         add, change or remove nothing. Needs the source repository
#                                         (RUSTFS_HA_SOURCE_REPO, RUSTFS_HA_REPORTS_DIR, RUSTFS_HA_POLICY),
#                                         so CI runs only the first part.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
lock="${root}/tools/import/import.lock"

sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

fail=0 n=0
while IFS=$'\t' read -r kind dest _src _path _from want; do
  [[ "${kind}" == file ]] || continue
  n=$((n + 1))
  if [[ ! -f "${root}/${dest}" ]]; then echo "FAIL ${dest}: in import.lock but missing" >&2; fail=1; continue; fi
  got="$(sha "${root}/${dest}")"
  if [[ "${got}" != "${want}" ]]; then echo "FAIL ${dest}: differs from the imported file recorded in import.lock" >&2; fail=1; fi
done <"${lock}"
if [[ "${fail}" -ne 0 ]]; then
  echo "  Imported files change at their source, then through tools/import-layer.sh. For a Dependabot" >&2
  echo "  update of an imported file, apply its diff to the source branch and import it (CONTRIBUTING.md)." >&2
fi
[[ "${fail}" -eq 0 ]] && echo "ok   ${n} imported files match import.lock"

if [[ "${1:-}" == --replay ]]; then
  # Directory sources have no commit to pin; the sha256 check above covers their files.
  refs=() only=""
  while IFS=$'\t' read -r kind name commit _base; do
    [[ "${kind}" == source && "${commit}" != content:* ]] || continue
    refs+=(--ref "${name}=${commit}")
    only="${only:+${only},}${name}"
  done <"${lock}"
  out="$(mktemp)"
  trap 'rm -f "${out}"' EXIT
  "${root}/tools/import-layer.sh" --dry-run --only "${only}" "${refs[@]}" >"${out}" 2>&1 || { tail -n 20 "${out}" >&2; exit 1; }
  summary="$(grep -E '^  [0-9]+ added, [0-9]+ changed, [0-9]+ removed' "${out}" | tail -n 1)"
  if [[ "${summary}" =~ ^\ \ 0\ added,\ 0\ changed,\ 0\ removed ]]; then
    echo "ok   replay at the locked commits changes nothing"
  else
    grep -E '^  (added|changed|removed) ' "${out}" >&2 || true
    echo "FAIL replay at the locked commits: ${summary:-no summary}" >&2
    fail=1
  fi
fi
exit "${fail}"
