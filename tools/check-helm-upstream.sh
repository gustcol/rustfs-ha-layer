#!/usr/bin/env bash
# Compare helm/rustfs-ha with the upstream chart it is derived from, as published at
# https://charts.rustfs.com, and fail when the set of differing files is not the one listed in
# helm/upstream-deviations.txt. Needs network access.
#
#   tools/check-helm-upstream.sh            check
#   tools/check-helm-upstream.sh --diff     also print the full diff
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
version="${UPSTREAM_CHART_VERSION:-1.0.7}"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
export HELM_PLUGINS="${work}/plugins"

helm pull rustfs --repo https://charts.rustfs.com --version "${version}" --untar -d "${work}" >/dev/null
up="${work}/rustfs"
ours="${root}/helm/rustfs-ha"

(cd "${up}" && find . -type f | sed 's#^\./##' | LC_ALL=C sort) >"${work}/up.list"
(cd "${ours}" && find . -type f | sed 's#^\./##' | LC_ALL=C sort) >"${work}/ours.list"
{
  comm -23 "${work}/up.list" "${work}/ours.list" | sed 's/^/removed /'
  comm -13 "${work}/up.list" "${work}/ours.list" | sed 's/^/added /'
  while IFS= read -r f; do
    cmp -s "${up}/${f}" "${ours}/${f}" || echo "changed ${f}"
  done < <(comm -12 "${work}/up.list" "${work}/ours.list")
} | LC_ALL=C sort -k2 >"${work}/actual"
grep -v -E '^[[:space:]]*(#|$)' "${root}/helm/upstream-deviations.txt" | LC_ALL=C sort -k2 >"${work}/expected"

if [[ "${1:-}" == --diff ]]; then
  diff -ru "${up}" "${ours}" || true
fi
if diff -u "${work}/expected" "${work}/actual"; then
  echo "ok   helm/rustfs-ha differs from upstream rustfs ${version} only in the listed files"
else
  echo "FAIL the differences from upstream rustfs ${version} changed; review them, then update helm/upstream-deviations.txt and NOTICE" >&2
  exit 1
fi
