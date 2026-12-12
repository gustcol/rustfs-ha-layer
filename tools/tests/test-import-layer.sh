#!/usr/bin/env bash
# Regression tests for tools/import-layer.sh. Each case builds a source repository with
# git mktree in a temporary sandbox, runs a copy of the import tool against a throwaway target
# repository, and asserts what it refuses and that nothing was written.
#
#   tools/tests/test-import-layer.sh
set -euo pipefail

if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
  echo "test-import-layer: needs bash 4 or newer" >&2
  exit 2
fi

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tools="$(cd "${here}/.." && pwd)"
box="$(mktemp -d "${TMPDIR:-/tmp}/test-import-layer.XXXXXX")"
box="$(cd -P "${box}" && pwd)"
trap 'rm -rf "${box}"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*" >&2; fail=1; }

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# ---------------------------------------------------------------- fixtures
src="${box}/src"
git init -q "${src}"
blob() { printf '%s\n' "$1" | git -C "${src}" hash-object -w --stdin; }
tree() { git -C "${src}" mktree -z; } # entries on stdin, NUL separated
commit() { git -C "${src}" commit-tree -p "$2" -m "$3" "$1"; }

empty_tree="$(tree </dev/null)"
base="$(git -C "${src}" commit-tree -m base "${empty_tree}")"
git -C "${src}" tag base "${base}"

good="$(blob 'layer file')"
mk_branch() { # mk_branch NAME TREE
  git -C "${src}" branch -f "$1" "$(commit "$2" "${base}" "$1")"
}

# good: layer/ok.txt
t_layer="$(printf '100644 blob %s\tok.txt\0' "${good}" | tree)"
mk_branch good "$(printf '040000 tree %s\tlayer\0' "${t_layer}" | tree)"

# dotdot: layer/../../../../../../escaped.txt, enough levels to leave the staging directory.
# git fsck checks every object in a repository, so this one lives in a repository of its own.
bad_src="${box}/src-dotdot"
git clone -q --no-checkout "${src}" "${bad_src}" 2>/dev/null
t="$(printf '100644 blob %s\tescaped.txt\0' "$(printf 'escaped\n' | git -C "${bad_src}" hash-object -w --stdin)" | git -C "${bad_src}" mktree -z)"
for _ in 1 2 3 4 5 6 7 8; do t="$(printf '040000 tree %s\t..\0' "${t}" | git -C "${bad_src}" mktree -z)"; done
t="$(printf '040000 tree %s\tlayer\0' "${t}" | git -C "${bad_src}" mktree -z)"
git -C "${bad_src}" branch -f dotdot "$(git -C "${bad_src}" commit-tree -p "${base}" -m dotdot "${t}")"

# symlink: layer/link -> /etc/passwd
link="$(printf '/etc/passwd' | git -C "${src}" hash-object -w --stdin)"
t="$({ printf '120000 blob %s\tlink\0' "${link}"; printf '100644 blob %s\tok.txt\0' "${good}"; } | tree)"
mk_branch symlink "$(printf '040000 tree %s\tlayer\0' "${t}" | tree)"

# tab and newline in a file name
t="$({ printf '100644 blob %s\ta\tb.txt\0' "${good}"; printf '100644 blob %s\tc\nd.txt\0' "${good}"; } | tree)"
mk_branch ctrl "$(printf '040000 tree %s\tlayer\0' "${t}" | tree)"

# dup: same destination from a second source
mk_branch dup "$(printf '040000 tree %s\tlayer\0' "${t_layer}" | tree)"

# env examples: a group id passes, a secret value is refused
envok="$(printf 'APP_SECRET_GID=10443\nAPP_SECRET_KEY=\n' | git -C "${src}" hash-object -w --stdin)"
envbad="$(printf 'APP_SECRET_KEY=hunter2\n' | git -C "${src}" hash-object -w --stdin)"
mk_branch envok "$(printf '040000 tree %s\tlayer\0' "$(printf '100644 blob %s\tapp.env.example\0' "${envok}" | tree)" | tree)"
mk_branch envbad "$(printf '040000 tree %s\tlayer\0' "$(printf '100644 blob %s\tapp.env.example\0' "${envbad}" | tree)" | tree)"

# ---------------------------------------------------------------- target repository
target="${box}/target"
reset_target() {
  rm -rf "${target}"
  mkdir -p "${target}/tools/import"
  cp "${tools}/import-layer.sh" "${tools}/check-private.sh" "${tools}/policy.tsv" "${target}/tools/"
  printf 'deny\t*.pem\n' >"${box}/policy.local"
  printf '# no rewrites\n' >"${target}/tools/import/rewrites.tsv"
  printf 'one\tchanged\tlayer/\tout/\n' >"${target}/tools/import/mapping.tsv"
  printf 'one\tgit\t%s\tbase\n' "$1" >"${target}/tools/import/sources.tsv"
  echo 'owned by the repository' >"${target}/README.md"
  echo 'outside' >"${box}/victim.txt"
}
snapshot() { (cd "${box}" && find target victim.txt -print 2>/dev/null | LC_ALL=C sort | while IFS= read -r p; do
  if [[ -f "${p}" ]]; then printf '%s %s\n' "${p}" "$(cksum <"${p}")"; else printf '%s\n' "${p}"; fi
done); }
run() { # run ARGS... ; output in ${box}/out, status in rc
  rc=0
  TMPDIR="${box}/tmp" "${target}/tools/import-layer.sh" --repo "${repo:-${src}}" --policy "${box}/policy.local" "$@" \
    >"${box}/out" 2>&1 || rc=$?
}
mkdir -p "${box}/tmp"

repo=""
expect_refused() { # expect_refused NAME TEXT ARGS...
  local name="$1" text="$2"; shift 2
  local before after
  before="$(snapshot)"
  run "$@"
  after="$(snapshot)"
  if [[ "${rc}" -eq 0 ]]; then
    bad "${name}: import succeeded"; sed 's/^/     /' "${box}/out" >&2
  elif ! grep -q -F -- "${text}" "${box}/out"; then
    bad "${name}: refused, but not with \"${text}\""; sed 's/^/     /' "${box}/out" >&2
  elif [[ "${before}" != "${after}" ]]; then
    bad "${name}: refused, but files changed"
  elif [[ -n "$(find "${box}" -name 'escaped*' -not -path "${src}/*")" ]]; then
    bad "${name}: a file escaped the staging directory"
  else
    ok "${name}: refused (${text}), nothing written"
  fi
}

# ---------------------------------------------------------------- cases
reset_target good
run
if [[ "${rc}" -eq 0 && -f "${target}/out/ok.txt" ]] && grep -q 'files rewritten: 0' "${box}/out"; then
  ok "a clean import writes its files and reports zero rewrites"
else
  bad "clean import failed (status ${rc})"; sed 's/^/     /' "${box}/out" >&2
fi
run
if [[ "${rc}" -eq 0 ]] && grep -q '0 added, 0 changed, 0 removed, 1 unchanged' "${box}/out"; then
  ok "a second run changes nothing"
else
  bad "second run was not a no-op"; sed 's/^/     /' "${box}/out" >&2
fi

reset_target envok
run
if [[ "${rc}" -eq 0 && -f "${target}/out/app.env.example" ]]; then
  ok "an example env file may set a *_GID value next to an empty secret"
else
  bad "example env file with a group id was refused (status ${rc})"; sed 's/^/     /' "${box}/out" >&2
fi
reset_target envbad
expect_refused "example env secret" "example file sets a secret value: APP_SECRET_KEY"

for mode in "--dry-run" ""; do
  reset_target dotdot
  # shellcheck disable=SC2086  # an empty mode is no argument
  repo="${bad_src}" expect_refused "dotdot ${mode:-write}" "git fsck failed" ${mode}
done

reset_target symlink
expect_refused "symlink entry" "symlink in the source tree" --dry-run

reset_target ctrl
expect_refused "tab and newline in names" "unsafe source path" --dry-run

reset_target good
printf 'one\tchanged\tlayer/ok.txt\tREADME.md\n' >"${target}/tools/import/mapping.tsv"
expect_refused "repository-owned destination" "owned by this repository"

reset_target good
printf 'one\tgit\tgood\tbase\ntwo\tgit\tdup\tbase\n' >"${target}/tools/import/sources.tsv"
printf 'two\tchanged\tlayer/\tout/\n' >>"${target}/tools/import/mapping.tsv"
expect_refused "two sources, one destination" "written by both one and two"

reset_target good
printf 'one\tchanged\tlayer/\t../outside/\n' >"${target}/tools/import/mapping.tsv"
expect_refused "destination with .. from the mapping" "unsafe destination"

reset_target good
printf 'one\tchanged\tlayer/\t/abs/\n' >"${target}/tools/import/mapping.tsv"
expect_refused "absolute destination" "unsafe destination"

# Crafted lock rows: a path outside the repository, and one through a symlinked directory.
for row in "../victim.txt" "linkdir/victim.txt"; do
  reset_target good
  ln -s .. "${target}/linkdir"
  printf 'source\tother\tdeadbeef\tdeadbeef\nfile\t%s\tother\tx\tdeadbeef\t0\n' "${row}" >"${target}/tools/import/import.lock"
  expect_refused "lock row ${row}" "outside the repository" --only one
  [[ -f "${box}/victim.txt" ]] || bad "lock row ${row}: victim file was deleted"
done

exit "${fail}"
