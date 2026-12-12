#!/usr/bin/env bash
# Validate every compose stack with "docker compose config" and dummy environment values, and
# check that the base stacks refuse to start without credentials.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
# shellcheck source=lib/stacks.sh
. "${here}/lib/stacks.sh"

fail=0
missing="$(unlisted_compose_files "${root}")"
if [[ -n "${missing}" ]]; then
  echo "FAIL compose files not listed in tools/lib/stacks.sh:" >&2
  printf '%s\n' "${missing}" | sed 's/^/  /' >&2
  fail=1
fi

for entry in "${UNCHECKED[@]}"; do
  echo "skip ${entry%%|*}: ${entry#*|}"
done

for entry in "${STACKS[@]}"; do
  IFS='|' read -r id dir files envfn <<<"${entry}"
  args=()
  for f in ${files}; do args+=(-f "${f}"); done
  if (cd "${root}/${dir}" && "${envfn}" "${root}/${dir}" && docker compose "${args[@]}" config -q); then
    echo "ok   ${id}"
  else
    echo "FAIL ${id}" >&2
    fail=1
  fi
  if [[ "${envfn}" == env_base ]]; then
    if (cd "${root}/${dir}" && env -u RUSTFS_ACCESS_KEY -u RUSTFS_SECRET_KEY -u HAPROXY_STATS_PASSWORD \
          docker compose "${args[@]}" config -q >/dev/null 2>&1); then
      echo "FAIL ${id}: config passed without credentials" >&2
      fail=1
    else
      echo "ok   ${id} refuses to run without credentials"
    fi
  fi
done
exit "${fail}"
