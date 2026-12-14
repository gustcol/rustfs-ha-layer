# Contributing

## Reviews, suggestions and bug reports

Outside review is the most useful contribution right now. [ROADMAP.md](ROADMAP.md) lists the open work
and, at the end, the questions where another point of view helps most. Open an issue for a question, a
wrong number, a claim that goes further than its evidence, or a test you would add. Say what you ran and
on what, if you ran something. A pull request is welcome too; because most files are imported (see the
next section), a change to an imported file may be applied at its source and imported, with credit in
the commit message.

## How content gets here

Most of this repository is imported. Work happens on branches of a RustFS working tree, and
`tools/import-layer.sh` copies what each branch added or changed, at a fixed commit, into the
layout described in `tools/import/mapping.tsv`, rewriting paths with `tools/import/rewrites.tsv`.
`tools/import/import.lock` records which commit every file came from.

So a fix to an imported file goes into its source branch, or into a rewrite rule when it is about
the move itself. An edit made here directly is overwritten by the next import. Files that are
maintained here: the top-level files, `docs/README.md`, `docs/ARCHITECTURE.md`, `docs/HISTORY.md`,
`deploy/compose/README.md`, `deploy/systemd/`, `helm/rustfs-ha/Chart.yaml`, `helm/ci/`,
`helm/README.md`, `helm/upstream-deviations.txt`, `tools/` and `.github/`.

Dependabot opens its updates against this repository, and some of them touch imported files (the
consumer SDK manifest, images in imported compose files). Those pull requests fail the `import-lock`
check by design. Apply the same diff to the source branch, import it, and close the Dependabot pull
request in favor of the import (see #29 and #31). Updates to files maintained here, such as the
workflows, can be merged as they are.

Rerunning the import:

```bash
tools/import-layer.sh --repo PATH-TO-WORKTREE --reports-dir PATH-TO-REPORTS \
  --policy PATH-TO-LOCAL-POLICY --dry-run
```

The local policy file lists names that must never be published (hosts, accounts). It has the
format of `tools/policy.tsv` and is never committed.

## Checks

`make check` runs everything that does not need network access or a running stack. Individual
targets:

| Target | What it runs | Needs |
|--------|--------------|-------|
| `make shellcheck` | shellcheck on every shell script | shellcheck |
| `make compose` | `docker compose config` on every stack, and the credential refusal | Docker |
| `make haproxy` | `haproxy -c` on every config, in the image its stack uses | Docker |
| `make helm` | `helm lint` and `helm template` for the values in `helm/ci`, plus assertions | Helm 3.8+ or 4 |
| `make promtool` | `promtool check rules` and `promtool test rules`, and the Helm-rendered rules | Docker, Helm, Python 3 |
| `make links` | relative links in Markdown (lychee, offline) | Docker |
| `make hadolint` | hadolint on every Dockerfile | Docker |
| `make actionlint` | actionlint on the workflows | Docker |
| `make python` | `ty check` on the Python files | ty |
| `make secrets` | gitleaks on the git history | Docker |
| `make files` | `tools/check-repo-files.sh`: no denied, empty, binary, symlinked or oversized files | none |
| `make private` | `tools/check-private.sh` | Perl; set `RUSTFS_HA_POLICY` to your local policy |
| `make helm-upstream` | compares the chart with the published upstream chart | Helm, network |
| `tools/ci/integration.sh kubernetes` | installs the chart on a kind cluster and runs `helm test` and an S3 round trip | Docker, kind, kubectl, Helm (`tools/ci/install-kind.sh`), about 6 GB of RAM |
| `make integration` | starts the distributed stack and runs the S3 smoke test | Docker, about 4 GB of RAM |

Commit messages: short imperative subject, a body that says why. One logical change per commit.
