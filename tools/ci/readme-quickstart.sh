#!/usr/bin/env bash
# Prints the first bash block of the "Quick start" section of a Markdown file.
#
#   tools/ci/readme-quickstart.sh README.md
#
# integration.sh quickstart runs that block, so the steps in the README cannot stop working unnoticed.
# Exit status 1 when the section or the block is missing or empty.
set -euo pipefail
awk '
  /^## / { insection = ($0 == "## Quick start") }
  insection && !inblock && /^```bash$/ { inblock = 1; next }
  inblock && /^```$/ { done = 1; exit }
  inblock { print; lines++ }
  END { exit (done && lines) ? 0 : 1 }
' "${1:?Markdown file}"
