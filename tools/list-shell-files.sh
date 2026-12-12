#!/usr/bin/env bash
# Print every shell script git tracks or would track: *.sh files plus files with a sh or bash shebang.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
git ls-files -co --exclude-standard | while IFS= read -r f; do
  [[ -f "${f}" ]] || continue
  if [[ "${f}" == *.sh ]]; then echo "${f}"; continue; fi
  IFS= read -r first <"${f}" || true
  if [[ "${first:-}" =~ ^\#!.*[/\ ](ba)?sh(\ |$) ]]; then
    echo "${f}"
  fi
done
