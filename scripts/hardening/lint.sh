#!/usr/bin/env bash
# Lint the container files of this repository: hadolint on Dockerfiles, Trivy
# config on Dockerfiles, compose files and the Helm chart, and shellcheck on
# the hardening scripts.
#
# Findings are split into two groups:
#   own       files added by the hardening layer (deploy/hardening/ and
#             scripts/hardening/). These must be clean; they decide the exit code.
#   upstream  files that come from the unmodified upstream project. They are
#             reported with full counts but do not fail the script unless
#             --strict is given.
#
# hadolint and Trivy run from their official container images with the repo
# mounted read-only. Trivy fetches its misconfiguration checks bundle at run
# time, so results age. shellcheck is the local binary.
set -euo pipefail

# Tool versions (pinned by tag; bump on purpose and re-run).
HADOLINT_IMAGE="${HADOLINT_IMAGE:-hadolint/hadolint:v2.16.1}"
TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy:0.77.0}"
CACHE_VOLUME="rustfs-hardening-scan-cache"

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

OUT_DIR="./hardening-reports"
STRICT=0

# Dockerfiles that belong to upstream.
UPSTREAM_DOCKERFILES=(
    Dockerfile
    Dockerfile.glibc
    Dockerfile.source
    Dockerfile.local
    Dockerfile.decommission-local
    .docker/compose/Dockerfile.local
)

usage() {
    cat << EOF
Usage: $(basename "$0") [options]

Run hadolint, trivy config and shellcheck over the container files.

Options:
  --out DIR     Report directory (default: ./hardening-reports). Do not commit it.
                Reports go to DIR/lint/.
  --strict      Also fail on HIGH/CRITICAL Trivy config findings in upstream files.
  -h, --help    Show this help.

Exit code: 1 if own files have a hadolint warning or error, a Trivy config
HIGH/CRITICAL finding, or a shellcheck finding; 2 on usage errors or a tool that
fails to run. Upstream findings only count with --strict.

Tools: $HADOLINT_IMAGE, $TRIVY_IMAGE, local shellcheck.
Note: Trivy has no scanner for Compose files, so it reports 0 config files for
them. The count of detected config files is printed for every group so that a
clean result is not mistaken for a checked one.
EOF
}

die() {
    echo "error: $*" >&2
    exit 2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --out)
            [ $# -ge 2 ] || die "--out needs a directory"
            OUT_DIR="$2"
            shift 2
            ;;
        --strict)
            STRICT=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1 (see --help)"
            ;;
    esac
done

for c in docker jq shellcheck; do
    command -v "$c" > /dev/null 2>&1 || die "missing required command: $c"
done

LINT_DIR="$OUT_DIR/lint"
mkdir -p "$LINT_DIR"
LINT_DIR=$(cd "$LINT_DIR" && pwd)
docker volume create "$CACHE_VOLUME" > /dev/null

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

status=0
report="$LINT_DIR/lint-summary.txt"
: > "$report"
say() {
    printf '%s\n' "$*" | tee -a "$report"
}

# ---------------------------------------------------------------- hadolint
# hadolint flags: -f json (output format), --no-fail (always exit 0; the gate is
# applied here). Docs: https://github.com/hadolint/hadolint
hadolint_group() {
    local label="$1" outfile="$2"
    shift 2
    local existing=() f
    for f in "$@"; do
        if [ -f "$REPO_ROOT/$f" ]; then
            existing+=("$f")
        else
            say "  (not present, skipped: $f)"
        fi
    done
    if [ ${#existing[@]} -eq 0 ]; then
        say "hadolint $label: no Dockerfiles"
        echo '[]' > "$outfile"
        return 0
    fi
    docker run --rm -v "$REPO_ROOT:/repo:ro" -w /repo "$HADOLINT_IMAGE" \
        hadolint -f json --no-fail "${existing[@]}" > "$outfile" 2> "$outfile.log" || die "hadolint failed, see $outfile.log"
    say "hadolint $label: $(jq -r '[.[].level] | group_by(.) | map("\(.[0])=\(length)") | join(" ") | if . == "" then "no findings" else . end' "$outfile") (files: ${#existing[@]})"
    jq -r '.[] | "  \(.file):\(.line) \(.code) \(.level): \(.message)"' "$outfile" | tee -a "$report"
}

say "== hadolint ($HADOLINT_IMAGE)"
own_dockerfiles=()
while IFS= read -r f; do
    own_dockerfiles+=("${f#"$REPO_ROOT"/}")
done < <(find "$REPO_ROOT/deploy/hardening" -type f \( -name 'Dockerfile*' -o -name '*.Dockerfile' \) 2> /dev/null | sort)
say "own Dockerfiles found: ${#own_dockerfiles[@]}"
if [ ${#own_dockerfiles[@]} -gt 0 ]; then
    hadolint_group "own" "$LINT_DIR/hadolint-own.json" "${own_dockerfiles[@]}"
    own_hl=$(jq '[.[] | select(.level == "error" or .level == "warning")] | length' "$LINT_DIR/hadolint-own.json")
    [ "$own_hl" -eq 0 ] || status=1
else
    echo '[]' > "$LINT_DIR/hadolint-own.json"
fi
hadolint_group "upstream" "$LINT_DIR/hadolint-upstream.json" "${UPSTREAM_DOCKERFILES[@]}"

# ------------------------------------------------------------- trivy config
# trivy config flags (https://trivy.dev/docs/latest/guide/scanner/misconfiguration/
# and `trivy config --help`):
#   --severity LIST      all severities here; the gate is applied on the JSON
#   --format json -o F   machine readable report
#   --helm-set K=V       value for rendering the chart (Trivy renders it first)
#   --helm-values F      extra values file
# Detected config file count comes from the INFO line in the log.
trivy_config() {
    local label="$1" target="$2" mount="$3" out="$4"
    shift 4
    docker run --rm \
        -e TRIVY_DISABLE_TELEMETRY=true \
        -v "$CACHE_VOLUME:/cache" \
        -v "$mount:/t:ro" \
        -v "$LINT_DIR:/out" \
        "$TRIVY_IMAGE" config \
        --cache-dir /cache/trivy \
        --severity UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL \
        --skip-version-check \
        --format json \
        --output "/out/$out" \
        "$@" \
        "$target" > "$LINT_DIR/$out.log" 2>&1 || die "trivy config failed for $label, see $LINT_DIR/$out.log"
    local n
    n=$(tr '\r' '\n' < "$LINT_DIR/$out.log" | sed -n 's/.*Detected config files[[:space:]]*num=\([0-9]*\).*/\1/p' | tail -1)
    local counts
    counts=$(jq -r '[.Results[]?.Misconfigurations[]?.Severity] | group_by(.) | map("\(.[0])=\(length)") | join(" ") | if . == "" then "no findings" else . end' "$LINT_DIR/$out")
    say "trivy config $label: config files detected=${n:-0}; $counts"
    if grep -q 'WARN.*Skipping chart' < <(tr '\r' '\n' < "$LINT_DIR/$out.log"); then
        say "  warning: a Helm chart was skipped, see $LINT_DIR/$out.log"
    fi
    jq -r '.Results[]? | .Target as $t | .Misconfigurations[]? | "  \(.Severity) \(.ID) \($t): \(.Title)"' "$LINT_DIR/$out" \
        | sort | tee -a "$report"
}

hc_count() {
    jq '[.Results[]?.Misconfigurations[]? | select(.Severity == "HIGH" or .Severity == "CRITICAL")] | length' "$LINT_DIR/$1"
}

say ""
say "== trivy config ($TRIVY_IMAGE)"

# Own files. The hardening compose files are included here, but Trivy cannot
# parse Compose files, so only a Dockerfile in that directory would be checked.
trivy_config "own (deploy/hardening)" /t "$REPO_ROOT/deploy/hardening" trivy-config-own.json
[ "$(hc_count trivy-config-own.json)" -eq 0 ] || status=1

# Upstream files: stage the root Dockerfiles and compose files and the upstream
# part of .docker/compose in one directory, so one run covers them.
mkdir -p "$STAGE/up/.docker/compose"
for f in "$REPO_ROOT"/Dockerfile* "$REPO_ROOT"/docker-compose*.yml; do
    [ -f "$f" ] && cp "$f" "$STAGE/up/"
done
for f in "$REPO_ROOT"/.docker/compose/*; do
    [ -f "$f" ] && cp "$f" "$STAGE/up/.docker/compose/"
done
trivy_config "upstream (Dockerfiles, root compose files, .docker/compose)" /t "$STAGE/up" trivy-config-upstream-docker.json

# The Helm chart is rendered before scanning. The chart refuses to render
# without a secret, so a placeholder Secret name (not a credential) is set.
trivy_config "upstream helm/rustfs-ha (default values)" /t/helm/rustfs-ha "$REPO_ROOT" trivy-config-upstream-helm.json \
    --helm-set secret.existingSecret=lint-placeholder
trivy_config "upstream helm/rustfs-ha (values-production.yaml)" /t/helm/rustfs-ha "$REPO_ROOT" trivy-config-upstream-helm-prod.json \
    --helm-set secret.existingSecret=lint-placeholder --helm-values /t/helm/rustfs-ha/values-production.yaml

up_hc=$(($(hc_count trivy-config-upstream-docker.json) + $(hc_count trivy-config-upstream-helm.json) + $(hc_count trivy-config-upstream-helm-prod.json)))
say "upstream HIGH/CRITICAL trivy config findings: $up_hc$([ "$STRICT" -eq 1 ] || echo ' (not gating without --strict)')"
if [ "$STRICT" -eq 1 ] && [ "$up_hc" -gt 0 ]; then status=1; fi

# -------------------------------------------------------------- shellcheck
say ""
say "== shellcheck ($(shellcheck --version | sed -n 's/^version: //p'))"
sc_files=()
while IFS= read -r f; do
    sc_files+=("$f")
done < <(find "$REPO_ROOT/scripts/hardening" -maxdepth 1 -type f -name '*.sh' | sort)
if [ ${#sc_files[@]} -eq 0 ]; then
    say "no shell scripts found under scripts/hardening"
else
    if shellcheck -x "${sc_files[@]}" > "$LINT_DIR/shellcheck.txt" 2>&1; then
        say "shellcheck own: ${#sc_files[@]} files, no findings"
    else
        say "shellcheck own: findings, see $LINT_DIR/shellcheck.txt"
        status=1
    fi
fi

say ""
say "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
say "result: $([ "$status" -eq 0 ] && echo PASS || echo FAIL) (gate: own files$([ "$STRICT" -eq 1 ] && echo ' and upstream trivy config'))"
exit "$status"
