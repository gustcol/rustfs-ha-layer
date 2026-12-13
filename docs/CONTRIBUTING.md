# Working on the lint checks

The CI job named "Lint (shellcheck, actionlint, hadolint, links, Python)" fails often when nobody
runs it first. `tools/lint/run.sh` runs the same checks with the same tool versions, on your
machine or on a server, so you find the problem before the push. CI calls the same script, so the
two cannot drift apart. The general rules for this repository (what is imported, what is
maintained here) are in [CONTRIBUTING.md](../CONTRIBUTING.md).

## Install the hooks

```bash
tools/lint/install-hooks.sh            # pre-commit, commit-msg and pre-push in this clone
tools/lint/install-hooks.sh --status
tools/lint/install-hooks.sh --uninstall
```

The hooks are plain shell scripts in `.git/hooks`, so nothing else has to be installed. If you
prefer the `pre-commit` package, use `tools/lint/install-hooks.sh --pre-commit-framework`; it
reads `.pre-commit-config.yaml`, which calls the same scripts. Every worktree of a clone shares
its hooks.

You need `git`, `bash` 4.4 or newer, `docker`, and `uv` or `pipx` (for `ty`). On macOS, install
bash with Homebrew; the script finds it by itself. `shellcheck` and `hadolint` on your PATH are
used when their version is the pinned one, otherwise the pinned image runs.

## What runs, and when

| Hook | Command | Files |
| --- | --- | --- |
| pre-commit | `tools/lint/run.sh --staged` | what is staged, as staged (not your working copy) |
| commit-msg | `tools/lint/commit-msg-check.sh` | the message |
| pre-push | `tools/lint/run.sh --changed <remote branch>` | files changed since the remote branch |

The checks, with the CI step each one matches:

| Check | What it does |
| --- | --- |
| `files` | `tools/check-repo-files.sh`: no file the layer does not need (the `deny` globs in `tools/policy.tsv`, such as `Cargo.*`, `*.rs`, caches, logs, archives, a real `.env`), and no empty, binary, symlinked or oversized (over 1 MiB) file |
| `shellcheck` | every `*.sh` file and every file with a sh or bash shebang |
| `tests` | `tools/tests/test-import-layer.sh` and `tools/tests/test-check-repo-files.sh`, only when those tools change in a hook |
| `import-lock` | imported files still match `tools/import/import.lock` |
| `actionlint` | the workflows, in the pinned image (it bundles its own shellcheck) |
| `hadolint` | every Dockerfile, with `.hadolint.yaml` |
| `links` | relative links, image paths and `#fragments` in Markdown, offline |
| `ty` | the Python files, with the pinned `ty` version and `ty.toml` |
| `compose`, `haproxy` | `docker compose config` with throwaway values, `haproxy -c`, the cache rule checks |
| `promtool` | alert rule checks and unit tests |
| `helm` | `helm lint` and the template matrix (needs `helm` and `yq` v4) |
| `private` | `tools/check-private.sh`; set `RUSTFS_HA_POLICY` to a local policy file to include your own terms |

The first eight are the CI Lint job. The others run in other CI jobs, but they fail late and are
cheap to run early. A hook only runs the checks that apply to the files it sees.

Tool versions and image digests are in `tools/lint/versions.conf`. To bump a tool, change it there
and nowhere else.

## Run the whole gate

```bash
tools/lint/run.sh --all                  # the whole tree, as CI does
tools/lint/run.sh --all --only lint      # only the CI Lint job
tools/lint/run.sh --all --ref HEAD       # a clean export of HEAD, ignoring local edits
tools/lint/run.sh --changed origin/main  # files changed against a base
tools/lint/run.sh --all --fix            # apply shellcheck's own suggestions, then check again
tools/lint/run.sh --list
```

Each finding is one line: tool, file and line, rule, message. A summary per tool follows, and the
exit status is not zero when anything failed. `--fix` only applies shellcheck suggestions. It
skips files with changes you have not staged. Other tools have no safe automatic fix, and the
repository does not enforce a formatter.

### On a server

Container checks and the heavy stack checks can run on another machine over ssh:

```bash
LINT_REMOTE=my-server tools/lint/run.sh --all
```

The tree is copied with rsync into a new directory under `/tmp` named `rustfsha-lint.*`, the checks
run there, and the directory is removed at the end. The server needs `docker`, `rsync`, `git` and
`bash`. Checks that are light and match the pinned version (`ty`, `shellcheck`, `hadolint` on your
PATH, `import-lock`, `private`) still run on your machine. Set `LINT_CONTAINERS=1` to ignore the
tools on your PATH and use only the pinned images, which is the closest match to CI.

Containers run under Docker's default AppArmor profile. Set `LINT_APPARMOR_PROFILE=name` to use
another one; with `LINT_REMOTE` the script picks `rustfs-hardening-default` when the server has it
loaded. The `links` check needs a profile that allows unix sockets, which Docker's default on some
Linux hosts does not.

A check that cannot run (no docker, no `helm`) is reported as SKIP. CI passes `--strict`, which
turns a SKIP into a failure.

## Commit messages

- English, plain ASCII.
- Subject of at most 72 characters, imperative, no trailing period.
- The body says why the change was made.
- Describe the change only. Do not mention how it was produced, and do not add co-author or
  generated-by trailers.

`tools/lint/commit-msg-check.sh` enforces this. Merge and revert subjects are not length checked.

## Emergency bypass

`git commit --no-verify` and `git push --no-verify` skip the hooks. Use them only when you must,
for example to save work on a broken machine. CI runs the same checks on every push and pull
request, so a skipped finding comes back as a red build.

## Reading a failing CI Lint job

1. Open the run and the failed job "Lint (shellcheck, actionlint, hadolint, links, Python)". It has
   one step named `lint`.
2. The log lists findings as `tool  file:line  [rule]  message`, and the same findings show as
   annotations on the files. The summary at the end names every tool that failed.
3. Reproduce it with `tools/lint/run.sh --all --only <tool>`. Use `--ref <sha>` to check the exact
   commit CI ran, even when your working tree has moved on.
4. `ty` errors come from the pinned version in `versions.conf`. A different `ty` on your machine
   can pass where CI fails; the script uses the pinned one through `uvx` or `pipx`.
5. A hadolint warning below the failure threshold in `.hadolint.yaml` is printed by hadolint but
   does not fail the job. The script reports only what makes the tool exit non-zero.
