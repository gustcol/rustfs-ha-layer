#!/usr/bin/env bash
# Tests of the IAM master key wrapper (compose/consumer/iam-key-entrypoint.sh) with the pinned RustFS image's own shell.
#   iamkey-test.sh [image]
# A key file that is empty, whitespace only, or has a key shorter than 32 characters must stop the start; a good file
# must export the key (and old keys) to the command. Key values are never printed.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
image=${1:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}
wrapper=$CONSUMER_COMPOSE_DIR/iam-key-entrypoint.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 755 "$work"
fail=0
good=$(printf 'k%.0s' $(seq 1 40))
old=$(printf 'o%.0s' $(seq 1 40))
run() { # run <name> <wanted exit> <wanted env lines (grep -c)> <file content...>
    local name=$1 want=$2 wantenv=$3 content=$4 rc n
    printf '%b' "$content" > "$work/key"
    chmod 644 "$work/key"
    out=$(docker run --rm --pull never --entrypoint /bin/sh -v "$wrapper:/w.sh:ro" -v "$work/key:/run/secrets/iam_master_key:ro" "$image" /w.sh /usr/bin/env 2>&1)
    rc=$?
    n=$(printf '%s\n' "$out" | grep -c '^RUSTFS_IAM_MASTER_KEY')
    if [ "$rc" -eq "$want" ] && [ "$n" -eq "$wantenv" ]; then echo "PASS $name (exit $rc, key variables $n)"; else echo "FAIL $name (exit $rc wanted $want, key variables $n wanted $wantenv)"; fail=1; fi
}
run "empty file" 1 0 ""
run "40 spaces" 1 0 "$(printf ' %.0s' $(seq 1 40))"
run "40 spaces and newline" 1 0 "$(printf ' %.0s' $(seq 1 40))\n"
run "blank lines only" 1 0 "\n\n\n"
run "31 characters" 1 0 "$(printf 'k%.0s' $(seq 1 31))"
run "good key" 0 1 "$good"
run "good key with newline and CRLF" 0 1 "$good\r\n"
run "padded key (spaces trimmed to 31)" 1 0 " $(printf 'k%.0s' $(seq 1 31)) "
run "current and one old key" 0 2 "$good\n$old\n"
run "current key and a short old key" 1 0 "$good\nshort\n"
echo "RESULT $([ $fail -eq 0 ] && echo PASS || echo FAIL)"
exit $fail
