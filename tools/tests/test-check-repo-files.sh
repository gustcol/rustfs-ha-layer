#!/usr/bin/env bash
# Regression tests for tools/check-repo-files.sh. Each case commits files into a throwaway
# repository that holds a copy of the check and of tools/policy.tsv, runs the check, and asserts
# whether it passes and which rule it names.
#
#   tools/tests/test-check-repo-files.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tools="$(cd "${here}/.." && pwd)"
box="$(mktemp -d "${TMPDIR:-/tmp}/test-check-repo-files.XXXXXX")"
trap 'rm -rf "${box}"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*" >&2; fail=1; }

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# fresh: a repository with only the check, the policy and one ordinary file.
fresh() {
  rm -rf "${box}/r"
  mkdir -p "${box}/r/tools"
  cp "${tools}/check-repo-files.sh" "${tools}/policy.tsv" "${box}/r/tools/"
  printf 'hello\n' >"${box}/r/README.md"
  git -C "${box}/r" init -q
}

# expect NAME pass|fail [TEXT]: run the check on everything staged; with fail, TEXT must appear.
expect() {
  local name="$1" want="$2" text="${3:-}" out rc=0
  git -C "${box}/r" add -A -f
  out="$(cd "${box}/r" && MAX_KIB="${MAX_KIB:-1024}" tools/check-repo-files.sh 2>&1)" || rc=$?
  if [[ "${want}" == pass && "${rc}" -eq 0 ]]; then
    ok "${name}"
  elif [[ "${want}" == fail && "${rc}" -eq 1 && "${out}" == *"${text}"* ]]; then
    ok "${name}"
  else
    bad "${name}: wanted ${want} ${text:+(${text}) }, got rc=${rc}: ${out}"
  fi
}

fresh
expect "clean tree passes" pass

fresh; printf '[package]\n' >"${box}/r/Cargo.toml"
expect "Cargo.toml at the top is refused" fail "deny glob 'Cargo.*'"

fresh; mkdir -p "${box}/r/deploy/x"; printf 'x\n' >"${box}/r/deploy/x/Cargo.lock"
expect "nested Cargo.lock is refused" fail "Cargo.*"

fresh; mkdir -p "${box}/r/src"; printf 'fn main() {}\n' >"${box}/r/src/main.rs"
expect "Rust source is refused" fail "'*.rs'"

fresh; mkdir -p "${box}/r/scripts/__pycache__"; printf 'x\n' >"${box}/r/scripts/__pycache__/a.cpython-312.pyc"
expect "Python cache is refused" fail "__pycache__"

fresh; mkdir -p "${box}/r/deploy/x/node_modules/p"; printf '{}\n' >"${box}/r/deploy/x/node_modules/p/package.json"
expect "node_modules is refused" fail "node_modules"

fresh; mkdir -p "${box}/r/deploy/x"; printf 'A=1\n' >"${box}/r/deploy/x/.env"
expect "a real .env is refused" fail "'.env'"

fresh; mkdir -p "${box}/r/deploy/x"; printf 'A=\n' >"${box}/r/deploy/x/.env.example"
expect ".env.example is allowed" pass

fresh; mkdir -p "${box}/r/scripts/sdk"; printf '{}\n' >"${box}/r/scripts/sdk/package-lock.json"
expect "an npm lock file is allowed" pass

fresh; printf 'x\n' >"${box}/r/run.log"
expect "a log file is refused" fail "'*.log'"

fresh; mkdir -p "${box}/r/.idea"; printf '<project/>\n' >"${box}/r/.idea/workspace.xml"
expect "editor configuration is refused" fail ".idea/*"

fresh; : >"${box}/r/empty.conf"
expect "an empty file is refused" fail "empty file"

fresh; mkdir -p "${box}/r/data"; : >"${box}/r/data/.gitkeep"
expect ".gitkeep may be empty" pass

fresh; printf 'a\000b\n' >"${box}/r/blob.dat"
expect "a binary file is refused" fail "binary file"

fresh; head -c 3072 /dev/zero | tr '\000' 'a' >"${box}/r/big.txt"
MAX_KIB=2 expect "a file above the size limit is refused" fail "above the 2 KiB limit"

fresh; ln -s README.md "${box}/r/link.md"
expect "a symbolic link is refused" fail "symbolic link"

fresh; printf 'x\n' >"${box}/r/notes.txt"; git -C "${box}/r" add -A
out="$(cd "${box}/r" && tools/check-repo-files.sh notes.txt README.md 2>&1)" || true
if [[ "${out}" == *"2 files ok"* ]]; then ok "explicit file list is checked"; else bad "explicit file list: ${out}"; fi

if [[ "${fail}" -ne 0 ]]; then
  echo "test-check-repo-files: FAILED"
  exit 1
fi
echo "test-check-repo-files: all passed"
