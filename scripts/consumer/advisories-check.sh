#!/usr/bin/env bash
# Recheck the upstream security advisories against the saved mapping for a release.
#
#   advisories-check.sh [-m mapping.json] [-i saved-list.json] <tag or version>
#
# Fetches the public advisory list with gh (read only) unless -i names a saved copy, then fails when an advisory is
# missing from the mapping, a range changed, a range includes the version, or the mapping holds an open verdict.
# Run it on decision day and again on upgrade day: drafts and embargoed advisories are not visible to it.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mapping="$here/advisories-1.0.7.json"
input=""
while getopts "m:i:" o; do
    case $o in
        m) mapping=$OPTARG ;;
        i) input=$OPTARG ;;
        *) echo "usage: $0 [-m mapping.json] [-i saved-list.json] <tag or version>" >&2; exit 64 ;;
    esac
done
shift $((OPTIND - 1))
ver=${1:?tag or version, for example 1.0.7}
ver=${ver#v}
case $ver in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *) echo "give a release tag or version; a bare commit id cannot be matched to a range" >&2; exit 64 ;;
esac
args=(--version "$ver" --mapping "$mapping")
[ -n "$input" ] && args+=(--input "$input")
exec python3 -I "$here/py/advisories.py" "${args[@]}"
