# Local checks. CI runs the same targets (.github/workflows/ci.yml).
# Tool images are pinned by digest; Dependabot does not update them here, so bump them together
# with the workflow when needed.

SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := check

# Tool pins for the lint checks are shared with tools/lint/run.sh.
include tools/lint/versions.conf
export PROMETHEUS_IMAGE
GITLEAKS_IMAGE := zricethezav/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f

LINT := tools/lint/run.sh --all --only

DOCKER_RUN := docker run --rm -v "$(CURDIR):/repo:ro" -w /repo

.PHONY: check import-lock import-lock-replay shellcheck compose haproxy helm helm-upstream promtool links hadolint actionlint \
        files python secrets private tests integration integration-all import-dry-run help

check: files shellcheck tests import-lock compose haproxy helm promtool links hadolint actionlint python secrets private ## everything without network or a running stack

help: ## list targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | sed 's/:.*## /\t/'

import-lock: ## every imported file matches tools/import/import.lock (--replay with the source repo: make import-lock-replay)
	$(LINT) import-lock

import-lock-replay: ## replay the import at the locked commits; needs RUSTFS_HA_SOURCE_REPO, RUSTFS_HA_REPORTS_DIR, RUSTFS_HA_POLICY
	tools/check-import-lock.sh --replay

files: ## no file the layer does not need (deny globs in tools/policy.tsv, empty, binary, large)
	$(LINT) files

tests: ## regression tests of the repository tools
	$(LINT) tests

shellcheck: ## shellcheck every shell script
	$(LINT) shellcheck

compose: ## docker compose config on every stack
	$(LINT) compose

haproxy: ## haproxy -c on every config, in the stack's image, and the cache rule check
	$(LINT) haproxy

helm: ## helm lint and template matrix with assertions
	$(LINT) helm

helm-upstream: ## compare the chart with the published upstream chart (network)
	tools/check-helm-upstream.sh

promtool: ## alert rules: promtool check and unit tests, Helm-rendered rules, asset checks
	$(LINT) promtool

links: ## relative links in Markdown
	$(LINT) links

hadolint: ## hadolint on every Dockerfile
	$(LINT) hadolint

actionlint: ## actionlint on the workflows (includes shellcheck of run steps)
	$(LINT) actionlint

python: ## ty (pinned in tools/lint/versions.conf) on the Python files
	$(LINT) ty

secrets: ## gitleaks on the history of the checked-out branch
	$(DOCKER_RUN) $(GITLEAKS_IMAGE) git --no-banner --redact --log-opts=HEAD /repo

private: ## private details check (set RUSTFS_HA_POLICY to the local policy file)
	$(LINT) private

integration: ## distributed stack, S3 smoke test through HAProxy
	tools/ci/integration.sh distributed

integration-all: ## every integration mode: distributed, hardened, encryption, backup (backup needs Linux)
	for m in distributed hardened encryption backup; do tools/ci/integration.sh $$m || exit 1; done

import-dry-run: ## dry run of the import (set RUSTFS_HA_SOURCE_REPO, RUSTFS_HA_REPORTS_DIR, RUSTFS_HA_POLICY)
	tools/import-layer.sh --dry-run
