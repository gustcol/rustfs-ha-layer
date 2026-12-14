#!/usr/bin/env bash
# Build the optional patched RustFS image, prove the binary is unchanged, and scan it.
#
#   build-patched.sh [--tag TAG] [--out DIR] [--no-scan]
#
# Builds deploy/consumer/patched/Dockerfile (the official image plus "apk upgrade") on THIS machine, so run it on
# a server, not on a laptop. The image is never pushed. Steps:
#   1  build with --no-cache, so a rebuild picks up the Alpine fixes of the day
#   2  print the image ID, and prove the RustFS binary and its entrypoint script have the same SHA-256 in the base image
#      and in the patched one, and that user, entrypoint, command, environment, ports and volumes are unchanged
#   3  scan the base and the patched image with Trivy and Grype, with the versions and flags of
#      scripts/hardening/scan-images.sh (vulnerability scanners only, platform linux/amd64, ignore files if the hardening
#      branch's deploy/hardening/scan exists). The images are scanned from a saved archive because the patched
#      one is not in any registry; the base is scanned the same way so the two counts compare.
#   4  gate: exit 1 on any HIGH or CRITICAL finding that has a fix, in either scanner, in the patched image.
#      Findings without a fix are counted and shown, and do not fail the gate.
# Writes before.summary.txt, after.summary.txt, the JSON reports and build.log to DIR (default ./patched-image-report).
#
# Environment: PATCHED_TAG (default rustfs-ha-consumer-patched:1.0.7), TRIVY_IMAGE, GRYPE_IMAGE, SCAN_CACHE_VOLUME
# (default rustfs-ha-consumer-scan-cache; it holds the scanner databases and is the only volume this script creates).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ctx=$here/../../deploy/consumer/patched
tag=${PATCHED_TAG:-rustfs-ha-consumer-patched:1.0.7}
out=./patched-image-report
scan=1
TRIVY_IMAGE=${TRIVY_IMAGE:-aquasec/trivy:0.77.0}
GRYPE_IMAGE=${GRYPE_IMAGE:-anchore/grype:v0.122.1}
cache=${SCAN_CACHE_VOLUME:-rustfs-ha-consumer-scan-cache}
cfg=$here/../../deploy/hardening/scan

die() { echo "error: $*" >&2; exit 2; }
while [ $# -gt 0 ]; do
    case "$1" in
        --tag) tag=${2:?}; shift 2 ;;
        --out) out=${2:?}; shift 2 ;;
        --no-scan) scan=0; shift ;;
        -h | --help | "") sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option $1" ;;
    esac
done
for c in docker jq; do command -v "$c" > /dev/null 2>&1 || die "missing command: $c"; done
[ -r "$ctx/Dockerfile" ] || die "missing $ctx/Dockerfile"
mkdir -p "$out"
out=$(cd "$out" && pwd)

base=$(sed -n 's/^FROM //p' "$ctx/Dockerfile" | head -n 1)
[ -n "$base" ] || die "no FROM line in the Dockerfile"
echo "base image: $base"
docker image inspect "$base" > /dev/null 2>&1 || docker pull -q "$base" > /dev/null

echo "== build"
docker build --no-cache --pull=false -t "$tag" "$ctx" > "$out/build.log" 2>&1 || { tail -n 20 "$out/build.log" >&2; die "build failed"; }
id=$(docker image inspect -f '{{.Id}}' "$tag")
echo "patched image: $tag"
echo "image id (digest of the image config): $id"
echo "note: a local image has no registry digest; pin the ID on the host that built it, or load it elsewhere with docker save and docker load"

echo "== binary and settings"
status=0
bin_of() { docker run --rm --pull never --entrypoint sh "$1" -c 'sha256sum /usr/bin/rustfs /etc/rustfs/entrypoint.sh'; }
b=$(bin_of "$base")
p=$(bin_of "$tag")
echo "base:    $(echo "$b" | tr '\n' ' ')"
echo "patched: $(echo "$p" | tr '\n' ' ')"
if [ "$b" = "$p" ] && [ -n "$b" ]; then echo "PASS rustfs binary and entrypoint script identical"; else echo "FAIL rustfs binary or entrypoint script differ"; status=1; fi
cfgof() { docker image inspect -f '{{json .Config}}' "$1" | jq -S '{User, Entrypoint, Cmd, Env, ExposedPorts, Volumes, WorkingDir}'; }
if [ "$(cfgof "$base")" = "$(cfgof "$tag")" ]; then echo "PASS user, entrypoint, command, environment, ports, volumes and workdir unchanged"; else
    echo "FAIL image settings differ"; diff <(cfgof "$base") <(cfgof "$tag") || true; status=1; fi
echo "base layers: $(docker image inspect -f '{{len .RootFS.Layers}}' "$base"), patched layers: $(docker image inspect -f '{{len .RootFS.Layers}}' "$tag")"
echo "changed packages:"
diff <(docker run --rm --pull never --entrypoint apk "$base" list -I 2> /dev/null | sort) <(docker run --rm --pull never --entrypoint apk "$tag" list -I 2> /dev/null | sort) | grep '^[<>]' | sed 's/^/  /' || true

if [ "$scan" -eq 0 ]; then exit "$status"; fi

echo "== scan"
docker volume create "$cache" > /dev/null
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
chmod 755 "$tmp"
trivy_args=()
grype_args=()
[ ! -r "$cfg/trivyignore.yaml" ] || trivy_args=(--ignorefile /scan/trivyignore.yaml)
[ ! -r "$cfg/grype.yaml" ] || grype_args=(-c /scan/grype.yaml)
scandir=$cfg
[ -d "$cfg" ] || scandir=$tmp
gate_fixed=0
scan_one() { # scan_one <name> <image>
    local name=$1 image=$2
    docker save "$image" -o "$tmp/$name.tar"
    chmod 644 "$tmp/$name.tar"
    docker run --rm -e TRIVY_DISABLE_TELEMETRY=true -v "$cache:/cache" -v "$scandir:/scan:ro" -v "$tmp:/in:ro" -v "$out:/out" "$TRIVY_IMAGE" image \
        --cache-dir /cache/trivy --input "/in/$name.tar" --scanners vuln --severity UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL --exit-code 0 \
        --skip-version-check --format json --output "/out/$name.trivy.json" ${trivy_args[@]+"${trivy_args[@]}"} > "$out/$name.trivy.log" 2>&1 \
        || { echo "FAIL trivy did not run for $name"; status=1; return; }
    docker run --rm -e GRYPE_DB_CACHE_DIR=/cache/grype -e GRYPE_CHECK_FOR_APP_UPDATE=false -v "$cache:/cache" -v "$scandir:/scan:ro" -v "$tmp:/in:ro" -v "$out:/out" \
        "$GRYPE_IMAGE" "docker-archive:/in/$name.tar" -o "json=/out/$name.grype.json" -q ${grype_args[@]+"${grype_args[@]}"} > "$out/$name.grype.log" 2>&1 \
        || { echo "FAIL grype did not run for $name"; status=1; return; }
    rm -f "$tmp/$name.tar"
    {
        echo "image: $image"
        echo "TRIVY severity total fixed unfixed"
        jq -r '[.Results[]?.Vulnerabilities[]?] as $v | ["CRITICAL","HIGH","MEDIUM","LOW","UNKNOWN"][] as $s | [$v[]|select(.Severity==$s)] as $m
            | "  \($s) \($m|length) \([$m[]|select((.FixedVersion//"")!="")]|length) \([$m[]|select((.FixedVersion//"")=="")]|length)"' "$out/$name.trivy.json"
        echo "TRIVY HIGH/CRITICAL with a fix (severity id package installed fixed):"
        jq -r '[.Results[]?.Vulnerabilities[]?|select((.Severity=="CRITICAL" or .Severity=="HIGH") and (.FixedVersion//"")!="")]|sort_by(.Severity,.VulnerabilityID)|.[]
            |"  \(.Severity) \(.VulnerabilityID) \(.PkgName) \(.InstalledVersion) \(.FixedVersion)"' "$out/$name.trivy.json"
        echo "GRYPE severity total fixed unfixed"
        jq -r '[.matches[]?] as $v | ["Critical","High","Medium","Low","Negligible","Unknown"][] as $s | [$v[]|select(.vulnerability.severity==$s)] as $m
            | "  \($s|ascii_upcase) \($m|length) \([$m[]|select(.vulnerability.fix.state=="fixed")]|length) \([$m[]|select(.vulnerability.fix.state!="fixed")]|length)"' "$out/$name.grype.json"
        echo "GRYPE HIGH/CRITICAL with a fix (severity id package installed fixed):"
        jq -r '[.matches[]?|select((.vulnerability.severity=="Critical" or .vulnerability.severity=="High") and .vulnerability.fix.state=="fixed")]|sort_by(.vulnerability.severity,.vulnerability.id)|.[]
            |"  \(.vulnerability.severity|ascii_upcase) \(.vulnerability.id) \(.artifact.name) \(.artifact.version) \(.vulnerability.fix.versions|join(","))"' "$out/$name.grype.json"
    } > "$out/$name.summary.txt"
    local t g
    t=$(jq '[.Results[]?.Vulnerabilities[]?|select((.Severity=="CRITICAL" or .Severity=="HIGH") and (.FixedVersion//"")!="")]|length' "$out/$name.trivy.json")
    g=$(jq '[.matches[]?|select((.vulnerability.severity=="Critical" or .vulnerability.severity=="High") and .vulnerability.fix.state=="fixed")]|length' "$out/$name.grype.json")
    echo "$name: HIGH or CRITICAL with a fix: trivy=$t grype=$g"
    gate_fixed=$((t + g))
}
scan_one before "$base"
before_gate=$gate_fixed
scan_one after "$tag"
if [ "$gate_fixed" -gt 0 ]; then echo "FAIL the patched image still has $gate_fixed HIGH or CRITICAL finding(s) with a fix (see $out/after.summary.txt)"; status=1
else echo "PASS no HIGH or CRITICAL finding with a fix in the patched image (the base had $before_gate)"; fi
echo "trivy $TRIVY_IMAGE, grype $GRYPE_IMAGE; reports in $out"
exit "$status"
