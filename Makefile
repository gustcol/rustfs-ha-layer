# Local checks. CI runs the same targets (.github/workflows/ci.yml).
# Tool images are pinned by digest; Dependabot does not update them here, so bump them together
# with the workflow when needed.

SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := check

ACTIONLINT_IMAGE := rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
GITLEAKS_IMAGE   := zricethezav/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f
HADOLINT_IMAGE   := hadolint/hadolint:v2.16.1@sha256:e34c5043282e5d76212d5aff8e0cf002fb9348d6ccf19bd487b4a4675a16ff6d
LYCHEE_IMAGE     := lycheeverse/lychee:0.24.2@sha256:e2d19e57cf6ab037026f20b8e449a1f30d9d7f81eef4194763aab2eab20bd28d
export PROMETHEUS_IMAGE := prom/prometheus:v3.17.0@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c

DOCKER_RUN := docker run --rm -v "$(CURDIR):/repo:ro" -w /repo

SHELL_FILES = $(shell tools/list-shell-files.sh)
PY_FILES = $(shell git ls-files -co --exclude-standard '*.py')
DOCKERFILES = $(shell git ls-files -co --exclude-standard | grep -E '(^|/)Dockerfile[^/]*$$')

.PHONY: check import-lock import-lock-replay shellcheck compose haproxy helm helm-upstream promtool links hadolint actionlint \
        python secrets private tests integration integration-all import-dry-run help

check: shellcheck tests import-lock compose haproxy helm promtool links hadolint actionlint python secrets private ## everything without network or a running stack

help: ## list targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | sed 's/:.*## /\t/'

import-lock: ## every imported file matches tools/import/import.lock (--replay with the source repo: make import-lock-replay)
	tools/check-import-lock.sh

import-lock-replay: ## replay the import at the locked commits; needs RUSTFS_HA_SOURCE_REPO, RUSTFS_HA_REPORTS_DIR, RUSTFS_HA_POLICY
	tools/check-import-lock.sh --replay

tests: ## regression tests of the repository tools
	tools/tests/test-import-layer.sh

shellcheck: ## shellcheck every shell script
	shellcheck $(SHELL_FILES)
	@echo "ok   shellcheck: $(words $(SHELL_FILES)) files"

compose: ## docker compose config on every stack
	tools/check-compose.sh

haproxy: ## haproxy -c on every config, in the stack's image, and the cache rule check
	tools/check-haproxy.sh
	tools/check-cache-rules.sh
	tools/check-cache-rules.sh --self-test

helm: ## helm lint and template matrix with assertions
	tools/check-helm.sh

helm-upstream: ## compare the chart with the published upstream chart (network)
	tools/check-helm-upstream.sh

promtool: ## alert rules: promtool check and unit tests, Helm-rendered rules, asset checks
	cd deploy/observability && PATH="$(CURDIR)/tools/ci/bin:$$PATH" scripts/promtool.sh check rules rules/rustfs-ha-alerts.yml
	cd deploy/observability && PATH="$(CURDIR)/tools/ci/bin:$$PATH" scripts/promtool.sh test rules tests/ha-alerts.test.yml
	python3 -I deploy/observability/scripts/gen_helm_rule.py --check
	python3 -I deploy/observability/scripts/check_ha_assets.py
	PATH="$(CURDIR)/tools/ci/bin:$$PATH" HELM_PLUGINS=/nonexistent deploy/observability/scripts/test-helm-rule.sh

links: ## relative links in Markdown
	$(DOCKER_RUN) $(LYCHEE_IMAGE) --offline --no-progress --include-fragments --root-dir /repo './**/*.md'

hadolint: ## hadolint on every Dockerfile
	@for f in $(DOCKERFILES); do echo "hadolint $$f"; $(DOCKER_RUN) $(HADOLINT_IMAGE) hadolint "$$f"; done

actionlint: ## actionlint on the workflows (includes shellcheck of run steps)
	$(DOCKER_RUN) $(ACTIONLINT_IMAGE) -color

python: ## ty on the Python files
	ty check $(PY_FILES)

secrets: ## gitleaks on the history of the checked-out branch
	$(DOCKER_RUN) $(GITLEAKS_IMAGE) git --no-banner --redact --log-opts=HEAD /repo

private: ## private details check (set RUSTFS_HA_POLICY to the local policy file)
	tools/check-private.sh

integration: ## distributed stack, S3 smoke test through HAProxy
	tools/ci/integration.sh distributed

integration-all: ## every integration mode: distributed, hardened, encryption, backup (backup needs Linux)
	for m in distributed hardened encryption backup; do tools/ci/integration.sh $$m || exit 1; done

import-dry-run: ## dry run of the import (set RUSTFS_HA_SOURCE_REPO, RUSTFS_HA_REPORTS_DIR, RUSTFS_HA_POLICY)
	tools/import-layer.sh --dry-run
