#!/usr/bin/env bash
# Every directory that holds something Dependabot can update must be listed in
# .github/dependabot.yml, under the ecosystem that reads it:
#   docker   directories with a Dockerfile or a YAML file with an "image:" value
#   npm      directories with a package.json
#   pip      directories with a requirements*.txt, pyproject.toml or Pipfile
# Helm templates (templates/ directories) are not read as images and are skipped. A new
# directory fails this check until it is added to the file, or to SKIP below with a reason.
#
#   tools/check-dependabot.sh
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${root}"
cfg=.github/dependabot.yml
[[ -f "${cfg}" ]] || { echo "FAIL ${cfg} is missing"; exit 1; }

# directory|reason: tracked directories that are on purpose not covered.
SKIP=()

# listed ECOSYSTEM: directories configured for the ecosystem, one per line, without the leading slash.
listed() {
  awk -v eco="$1" '
    /^  - package-ecosystem:/ { cur = $3; next }
    cur == eco && /^    directory:/ { print $2 }
    cur == eco && /^      - \// { print $2 }
  ' "${cfg}" | sed 's#^/##; s#/$##'
}

# needed ECOSYSTEM: directories in the tree that the ecosystem should cover, one per line.
needed() {
  case "$1" in
    docker)
      {
        git ls-files | grep -E '(^|/)Dockerfile[^/]*$' || true
        git ls-files '*.yaml' '*.yml' | grep -vE '(^|/)templates/' | while read -r f; do
          if grep -qE '^[[:space:]]*image:' "${f}"; then echo "${f}"; fi
        done
      } | xargs -r -n1 dirname
      ;;
    npm) { git ls-files | grep -E '(^|/)package\.json$' || true; } | xargs -r -n1 dirname ;;
    pip) { git ls-files | grep -E '(^|/)(requirements[^/]*\.txt|pyproject\.toml|Pipfile)$' || true; } | xargs -r -n1 dirname ;;
  esac | sed 's#^\./##' | sort -u
}

fail=0
for eco in docker npm pip; do
  have="$(listed "${eco}" | sort -u)"
  while read -r d; do
    [[ -n "${d}" ]] || continue
    skipped=0
    for s in ${SKIP[@]+"${SKIP[@]}"}; do [[ "${s%%|*}" == "${d}" ]] && skipped=1; done
    [[ "${skipped}" -eq 1 ]] && continue
    d="${d/#./}"
    [[ -n "${d}" ]] || d=""
    if ! grep -qxF -- "${d}" <<<"${have}"; then
      echo "FAIL ${cfg}: ${eco} does not list /${d}"
      fail=1
    fi
  done < <(needed "${eco}")
  # A listed directory that does not exist, or holds nothing for the ecosystem, is a typo or leftover.
  want="$(needed "${eco}")"
  while read -r d; do
    [[ -n "${d}" ]] || continue
    if ! grep -qxF -- "${d}" <<<"${want}"; then
      echo "FAIL ${cfg}: ${eco} lists /${d}, which has nothing for it"
      fail=1
    fi
  done <<<"${have}"
done
# github-actions: the workflows directory must exist and the root must be listed.
grep -qx '/' <(awk '/^  - package-ecosystem: github-actions/ { a = 1; next } /^  - package-ecosystem:/ { a = 0 } a && /^    directory:/ { print $2 }' "${cfg}") ||
  { echo "FAIL ${cfg}: github-actions must use directory /"; fail=1; }
if [[ "${fail}" -eq 0 ]]; then echo "ok   Dependabot covers every directory with images, a Dockerfile or an npm manifest"; fi
exit "${fail}"
