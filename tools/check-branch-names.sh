#!/usr/bin/env bash
# Fail when tracked text refers to a private component branch by name (for example "the
# `ha-layer` branch" or "branch encryption-layer"). Several of those names are also real
# directory and script names (scripts/pq/external-kms/, rustfs-ha-mitigations.rules.yml); only
# branch-like usage is matched: next to the word branch, tip or worktree, as origin/NAME, or as a
# bare name in backticks. tools/import/ is skipped: its tables name the sources on purpose.
#
#   tools/check-branch-names.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"
cd "${root}"
names='ha-layer|encryption-layer|container-hardening|ha-observability|backup-drill|hsm-yubihsm|external-kms|fs-preflight|consumer-profile|ha-mitigations|two-site-replication|rustfs-1\.0\.7-fixes|perf-harness'
export NAMES="${names}"
# shellcheck disable=SC2016  # the perl program is single quoted on purpose
hits="$(git ls-files -z -- . ':!tools/import' ':!tools/check-branch-names.sh' ':!.gitleaksignore' ':!docs/images' |
  xargs -0 perl -ne '
    BEGIN { $n = $ENV{NAMES}; }
    $b = "(?<![\\w/.-])(?:$n)(?![\\w/.-])";
    if (/\bbranch(?:es)?\W+(?:\w+\W+)?$b/i || /$b\W{0,3}\b(?:branch|tip|worktree)\b/i || /\b(?:origin|refs\/heads)\/(?:$n)\b/ || /`(?:$n)`/) {
      print "$ARGV:$.: $_";
    }
    close ARGV if eof;' 2>/dev/null || true)"
if [[ -n "${hits}" ]]; then
  echo "FAIL a private component branch is named in tracked text:" >&2
  printf '%s\n' "${hits}" >&2
  exit 1
fi
echo "ok   no private component branch names in tracked text"
