#!/usr/bin/env bash
# Scan the pinned RustFS and HAProxy images with Trivy and Grype.
#
# Both scanners run from their official container images and read the target
# images straight from the registry. No docker socket is mounted into them.
#
# IMPORTANT: the vulnerability databases are downloaded when the scan runs
# (Trivy DB from an OCI registry, Grype DB from the Anchore listing). The same
# image digest can therefore give different results next week. The summary
# records the run date and the DB build dates so a report can be dated.
#
# The scanner DB caches live in a local named docker volume (see CACHE_VOLUME).
# It exists only on the machine that runs the script.
set -euo pipefail

# Scanner versions (pinned by tag; bump on purpose and re-run).
TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy:0.77.0}"
GRYPE_IMAGE="${GRYPE_IMAGE:-anchore/grype:v0.122.1}"
CACHE_VOLUME="rustfs-hardening-scan-cache"

DEFAULT_RUSTFS_IMAGE="rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c"
DEFAULT_HAPROXY_IMAGE="haproxy:3.0.30-alpine@sha256:d2b3567d836f3b7d174edb6d6f611ed5308e7966e53a9cd9a597e0415a298efd"

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
SCAN_CFG_DIR="$REPO_ROOT/deploy/hardening/scan"
TRIVY_IGNORE="trivyignore.yaml"
GRYPE_CFG="grype.yaml"

OUT_DIR="./hardening-reports"
PLATFORM="linux/amd64"
IGNORE_UNFIXED=0

usage() {
    cat << EOF
Usage: $(basename "$0") [options] [IMAGE...]

Scan container images with Trivy and Grype and write reports.

Images come from, in order: the arguments, then the env vars RUSTFS_IMAGE and
HAPROXY_IMAGE, then the built-in pinned defaults.

Options:
  --out DIR          Report directory (default: ./hardening-reports). Do not commit it.
  --platform P       Image platform to scan (default: linux/amd64).
  --ignore-unfixed   Hide findings that have no fix yet. Off by default: unfixed
                     findings are reported and counted separately, and they still
                     fail the gate unless listed in the ignore files.
  -h, --help         Show this help.

Reports per image (under --out):
  <name>.trivy.json, <name>.grype.json, <name>.summary.txt
and one scan-summary.txt for the whole run.

Gate: exit 1 if either scanner finds a HIGH or CRITICAL issue that is not
covered by the ignore files in deploy/hardening/scan/, or if a scanner
fails to run. The exit happens after all scans and reports are written.

Scanner images: $TRIVY_IMAGE, $GRYPE_IMAGE
Cache volume:   $CACHE_VOLUME
EOF
}

die() {
    echo "error: $*" >&2
    exit 2
}

images=()
while [ $# -gt 0 ]; do
    case "$1" in
        --out)
            [ $# -ge 2 ] || die "--out needs a directory"
            OUT_DIR="$2"
            shift 2
            ;;
        --platform)
            [ $# -ge 2 ] || die "--platform needs a value"
            PLATFORM="$2"
            shift 2
            ;;
        --ignore-unfixed)
            IGNORE_UNFIXED=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        --)
            shift
            images+=("$@")
            break
            ;;
        -*)
            die "unknown option: $1 (see --help)"
            ;;
        *)
            images+=("$1")
            shift
            ;;
    esac
done

if [ ${#images[@]} -eq 0 ]; then
    images=("${RUSTFS_IMAGE:-$DEFAULT_RUSTFS_IMAGE}" "${HAPROXY_IMAGE:-$DEFAULT_HAPROXY_IMAGE}")
fi

for c in docker jq; do
    command -v "$c" > /dev/null 2>&1 || die "missing required command: $c"
done
[ -r "$SCAN_CFG_DIR/$TRIVY_IGNORE" ] || die "missing $SCAN_CFG_DIR/$TRIVY_IGNORE"
[ -r "$SCAN_CFG_DIR/$GRYPE_CFG" ] || die "missing $SCAN_CFG_DIR/$GRYPE_CFG"

mkdir -p "$OUT_DIR"
OUT_DIR=$(cd "$OUT_DIR" && pwd)
docker volume create "$CACHE_VOLUME" > /dev/null

# Trivy flags used below (https://trivy.dev/docs/latest/guide/target/container_image/
# and https://trivy.dev/docs/latest/guide/configuration/filtering/):
#   --image-src remote   read the image from the registry, not a local daemon
#   --platform P         pick the os/arch from a multi-arch index
#   --severity LIST      which severities to report (all of them here; the gate is
#                        applied afterwards so the counts stay complete)
#   --exit-code 0        do not let Trivy decide pass/fail; this script gates on the JSON
#   --ignorefile F       YAML ignore file (id, paths, purls, expired_at, statement)
#   --ignore-unfixed     only added when asked for on the command line
#   --format json -o F   machine readable report
trivy_scan() {
    local image="$1" out_file="$2" extra=()
    [ "$IGNORE_UNFIXED" -eq 1 ] && extra+=(--ignore-unfixed)
    docker run --rm \
        -e TRIVY_DISABLE_TELEMETRY=true \
        -v "$CACHE_VOLUME:/cache" \
        -v "$SCAN_CFG_DIR:/scan:ro" \
        -v "$OUT_DIR:/out" \
        "$TRIVY_IMAGE" image \
        --cache-dir /cache/trivy \
        --image-src remote \
        --platform "$PLATFORM" \
        --scanners vuln \
        --severity UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL \
        --exit-code 0 \
        --ignorefile "/scan/$TRIVY_IGNORE" \
        --skip-version-check \
        --format json \
        --output "/out/$out_file" \
        ${extra[@]+"${extra[@]}"} \
        "$image"
}

# Grype flags used below (https://github.com/anchore/grype, README and `grype --help`):
#   registry:IMAGE       pull from the registry, no daemon needed
#   --platform P         platform for container image sources
#   -c FILE              config file (holds the ignore rules)
#   --fail-on high       exit code 2 if a match of severity >= high remains
#   -o json=FILE         write the JSON report to FILE
#   --only-fixed         only added when --ignore-unfixed is used
# Exit code 2 means "findings at or above the threshold"; the report is still written.
grype_scan() {
    local image="$1" out_file="$2" extra=()
    [ "$IGNORE_UNFIXED" -eq 1 ] && extra+=(--only-fixed)
    docker run --rm \
        -e GRYPE_DB_CACHE_DIR=/cache/grype \
        -e GRYPE_CHECK_FOR_APP_UPDATE=false \
        -v "$CACHE_VOLUME:/cache" \
        -v "$SCAN_CFG_DIR:/scan:ro" \
        -v "$OUT_DIR:/out" \
        "$GRYPE_IMAGE" \
        "registry:$image" \
        --platform "$PLATFORM" \
        -c "/scan/$GRYPE_CFG" \
        --fail-on high \
        -o "json=/out/$out_file" \
        -q \
        ${extra[@]+"${extra[@]}"}
}

# jq program: severity counts split by fixed/unfixed, as "SEV total fixed unfixed" lines.
IFS= read -r -d '' TRIVY_COUNTS << 'JQ' || true
  [.Results[]?.Vulnerabilities[]?] as $v
  | ["CRITICAL","HIGH","MEDIUM","LOW","UNKNOWN"][] as $s
  | [$v[] | select(.Severity == $s)] as $m
  | "\($s) \($m | length) \([$m[] | select((.FixedVersion // "") != "")] | length) \([$m[] | select((.FixedVersion // "") == "")] | length)"
JQ
IFS= read -r -d '' TRIVY_HIGHS << 'JQ' || true
  [.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL" or .Severity == "HIGH")]
  | sort_by(.Severity, .VulnerabilityID)
  | .[] | "\(.Severity)\t\(.VulnerabilityID)\t\(.PkgName)\t\(.InstalledVersion)\t\(if (.FixedVersion // "") == "" then "(no fix)" else .FixedVersion end)\t\(.Title // "")"
JQ
IFS= read -r -d '' GRYPE_COUNTS << 'JQ' || true
  [.matches[]?] as $v
  | ["Critical","High","Medium","Low","Negligible","Unknown"][] as $s
  | [$v[] | select(.vulnerability.severity == $s)] as $m
  | "\($s | ascii_upcase) \($m | length) \([$m[] | select(.vulnerability.fix.state == "fixed")] | length) \([$m[] | select(.vulnerability.fix.state != "fixed")] | length)"
JQ
IFS= read -r -d '' GRYPE_HIGHS << 'JQ' || true
  [.matches[]? | select(.vulnerability.severity == "Critical" or .vulnerability.severity == "High")]
  | sort_by(.vulnerability.severity, .vulnerability.id)
  | .[] | "\(.vulnerability.severity | ascii_upcase)\t\(.vulnerability.id)\t\(.artifact.name)\t\(.artifact.version)\t\(if (.vulnerability.fix.versions | length) == 0 then "(no fix)" else (.vulnerability.fix.versions | join(",")) end)\t\((.vulnerability.description // .relatedVulnerabilities[0].description // "") | .[0:100])"
JQ

run_date=$(date -u +%Y-%m-%dT%H:%M:%SZ)
today=$(date -u +%Y-%m-%d)

# Scanner versions and DB build dates. Trivy needs a DB download to report its DB
# metadata, so these are read after the first scan has populated the cache.
db_info() {
    local t_ver t_db g_ver g_db
    t_ver=$(docker run --rm "$TRIVY_IMAGE" version --format json 2> /dev/null | jq -r '.Version // "unknown"' || echo unknown)
    t_db=$(docker run --rm -v "$CACHE_VOLUME:/cache" "$TRIVY_IMAGE" version --cache-dir /cache/trivy --format json 2> /dev/null \
        | jq -r '.VulnerabilityDB | "version \(.Version), built \(.UpdatedAt), downloaded \(.DownloadedAt)"' 2> /dev/null || echo unknown)
    g_ver=$(docker run --rm "$GRYPE_IMAGE" version -o json 2> /dev/null | jq -r '.version // "unknown"' || echo unknown)
    g_db=$(docker run --rm -e GRYPE_DB_CACHE_DIR=/cache/grype -v "$CACHE_VOLUME:/cache" "$GRYPE_IMAGE" db status -o json 2> /dev/null \
        | jq -r '"schema \(.schemaVersion), built \(.built), valid \(.valid)"' 2> /dev/null || echo unknown)
    printf 'trivy   %s (image %s)\n        DB: %s\n' "$t_ver" "$TRIVY_IMAGE" "${t_db:-unknown}"
    printf 'grype   %s (image %s)\n        DB: %s\n' "$g_ver" "$GRYPE_IMAGE" "${g_db:-unknown}"
}

# Warn about ignore entries whose expiry has passed. Trivy drops expired entries on
# its own; Grype has no expiry field, so entries carry "expires=YYYY-MM-DD" in the
# reason text and this check enforces it.
expired_ignores() {
    local f="$SCAN_CFG_DIR/$GRYPE_CFG" d found=0
    while read -r d; do
        [ -n "$d" ] || continue
        if [[ "$d" < "$today" ]]; then
            echo "expired grype ignore entry (expires=$d)" >&2
            found=1
        fi
    done < <(grep -oE 'expires=[0-9]{4}-[0-9]{2}-[0-9]{2}' "$f" | cut -d= -f2 || true)
    return "$found"
}

status=0
rows=()
summary_all="$OUT_DIR/scan-summary.txt"

expired_ignores || status=1

for image in "${images[@]}"; do
    name=${image%%@*}
    name=${name//[\/:]/_}
    t_json="$name.trivy.json"
    g_json="$name.grype.json"
    summary="$OUT_DIR/$name.summary.txt"
    echo "== scanning $image" >&2

    t_rc=0
    g_rc=0
    rm -f "$OUT_DIR/$t_json" "$OUT_DIR/$g_json"
    trivy_scan "$image" "$t_json" > "$OUT_DIR/$name.trivy.log" 2>&1 || t_rc=$?
    grype_scan "$image" "$g_json" > "$OUT_DIR/$name.grype.log" 2>&1 || g_rc=$?

    t_ok=1
    g_ok=1
    [ "$t_rc" -eq 0 ] && [ -s "$OUT_DIR/$t_json" ] || t_ok=0
    # Grype exits 2 when the --fail-on threshold is hit; that is not a scanner error.
    { [ "$g_rc" -eq 0 ] || [ "$g_rc" -eq 2 ]; } && [ -s "$OUT_DIR/$g_json" ] || g_ok=0

    t_gate="n/a"
    g_gate="n/a"
    if [ "$t_ok" -eq 1 ]; then
        t_gate=$(jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL" or .Severity == "HIGH")] | length' "$OUT_DIR/$t_json")
    else
        status=1
        echo "trivy failed for $image (exit $t_rc), see $OUT_DIR/$name.trivy.log" >&2
    fi
    if [ "$g_ok" -eq 1 ]; then
        g_gate=$(jq '[.matches[]? | select(.vulnerability.severity == "Critical" or .vulnerability.severity == "High")] | length' "$OUT_DIR/$g_json")
        # Cross-check: exit 2 and a non-zero HIGH/CRITICAL count must agree.
        if [ "$g_rc" -eq 2 ] && [ "$g_gate" -eq 0 ]; then
            echo "warning: grype exited 2 but the report has no HIGH/CRITICAL match" >&2
            g_gate=1
        fi
    else
        status=1
        echo "grype failed for $image (exit $g_rc), see $OUT_DIR/$name.grype.log" >&2
    fi
    if [ "$t_gate" != "n/a" ] && [ "$t_gate" -gt 0 ]; then status=1; fi
    if [ "$g_gate" != "n/a" ] && [ "$g_gate" -gt 0 ]; then status=1; fi

    {
        echo "image:     $image"
        echo "platform:  $PLATFORM"
        echo "run date:  $run_date"
        echo "unfixed findings hidden: $([ "$IGNORE_UNFIXED" -eq 1 ] && echo yes || echo no)"
        echo
        if [ "$t_ok" -eq 1 ]; then
            echo "TRIVY: severity, total, fixed, unfixed"
            jq -r "$TRIVY_COUNTS" "$OUT_DIR/$t_json" | awk '{printf "  %-10s %5d %5d %5d\n", $1, $2, $3, $4}'
            echo "TRIVY HIGH/CRITICAL (severity, id, package, installed, fixed, title):"
            jq -r "$TRIVY_HIGHS" "$OUT_DIR/$t_json" | sed 's/^/  /' || true
        else
            echo "TRIVY: scan failed (exit $t_rc)"
        fi
        echo
        if [ "$g_ok" -eq 1 ]; then
            echo "GRYPE: severity, total, fixed, unfixed"
            jq -r "$GRYPE_COUNTS" "$OUT_DIR/$g_json" | awk '{printf "  %-10s %5d %5d %5d\n", $1, $2, $3, $4}'
            echo "GRYPE HIGH/CRITICAL (severity, id, package, installed, fixed, description):"
            jq -r "$GRYPE_HIGHS" "$OUT_DIR/$g_json" | sed 's/^/  /' || true
        else
            echo "GRYPE: scan failed (exit $g_rc)"
        fi
    } > "$summary"

    t_c=$([ "$t_ok" -eq 1 ] && jq -r "$TRIVY_COUNTS" "$OUT_DIR/$t_json" | awk '$1=="CRITICAL"{c=$2} $1=="HIGH"{h=$2} $1=="MEDIUM"{m=$2} $1=="LOW"{l=$2} END{printf "%d/%d/%d/%d", c, h, m, l}' || echo "failed")
    g_c=$([ "$g_ok" -eq 1 ] && jq -r "$GRYPE_COUNTS" "$OUT_DIR/$g_json" | awk '$1=="CRITICAL"{c=$2} $1=="HIGH"{h=$2} $1=="MEDIUM"{m=$2} $1=="LOW"{l=$2} END{printf "%d/%d/%d/%d", c, h, m, l}' || echo "failed")
    rows+=("$(printf '%-34s trivy %-14s grype %-14s gate H+C: trivy=%s grype=%s' "${image:0:34}" "$t_c" "$g_c" "$t_gate" "$g_gate")")
done

{
    echo "scan run:  $run_date"
    echo "platform:  $PLATFORM"
    db_info
    echo
    echo "image                              counts are CRITICAL/HIGH/MEDIUM/LOW"
    printf '%s\n' "${rows[@]}"
    echo
    echo "ignore files: $SCAN_CFG_DIR/$TRIVY_IGNORE, $SCAN_CFG_DIR/$GRYPE_CFG"
    echo "result: $([ "$status" -eq 0 ] && echo PASS || echo FAIL) (gate: HIGH or CRITICAL not covered by the ignore files)"
} | tee "$summary_all"

echo >&2
echo "per-image detail: $OUT_DIR/*.summary.txt" >&2
exit "$status"
