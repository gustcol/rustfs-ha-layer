#!/usr/bin/env bash
# Generate an SBOM (CycloneDX JSON and SPDX JSON) for each pinned image with Syft.
#
# Syft runs from its official container image and reads the target images
# straight from the registry (registry: scheme). No docker socket is mounted.
# Syft itself needs no vulnerability DB, but the SBOM content is only a
# snapshot of the image at the given digest, so keep it next to the digest.
set -euo pipefail

# Scanner version (pinned by tag; bump on purpose).
SYFT_IMAGE="${SYFT_IMAGE:-anchore/syft:v1.57.2}"
CACHE_VOLUME="rustfs-hardening-scan-cache"

DEFAULT_RUSTFS_IMAGE="rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c"
DEFAULT_HAPROXY_IMAGE="haproxy:3.0.30-alpine@sha256:d2b3567d836f3b7d174edb6d6f611ed5308e7966e53a9cd9a597e0415a298efd"

OUT_DIR="./hardening-reports"
PLATFORM="linux/amd64"

usage() {
    cat << EOF
Usage: $(basename "$0") [options] [IMAGE...]

Write CycloneDX JSON and SPDX JSON SBOMs for container images.

Images come from, in order: the arguments, then the env vars RUSTFS_IMAGE and
HAPROXY_IMAGE, then the built-in pinned defaults.

Options:
  --out DIR          Report directory (default: ./hardening-reports). Do not commit it.
                     SBOMs go to DIR/sbom/.
  --platform P       Image platform (default: linux/amd64).
  -h, --help         Show this help.

Output per image: <name>.cdx.json and <name>.spdx.json.
Scanner image: $SYFT_IMAGE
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

mkdir -p "$OUT_DIR/sbom"
OUT_DIR=$(cd "$OUT_DIR" && pwd)
docker volume create "$CACHE_VOLUME" > /dev/null

# Syft flags (https://github.com/anchore/syft, README and `syft --help`):
#   registry:IMAGE            pull from the registry
#   --platform P              platform for container image sources
#   -o FORMAT=FILE            write that format to FILE; repeat for several formats
#   cyclonedx-json, spdx-json format names
#   -q                        no progress output
syft_run() {
    local image="$1" name="$2"
    docker run --rm \
        -e SYFT_CHECK_FOR_APP_UPDATE=false \
        -e XDG_CACHE_HOME=/cache/syft \
        -v "$CACHE_VOLUME:/cache" \
        -v "$OUT_DIR/sbom:/out" \
        "$SYFT_IMAGE" \
        "registry:$image" \
        --platform "$PLATFORM" \
        -o "cyclonedx-json=/out/$name.cdx.json" \
        -o "spdx-json=/out/$name.spdx.json" \
        -q
}

status=0
printf '%-32s %9s %9s %9s\n' "image" "cdx pkgs" "cdx files" "spdx pkgs"
for image in "${images[@]}"; do
    name=${image%%@*}
    name=${name//[\/:]/_}
    rc=0
    syft_run "$image" "$name" > "$OUT_DIR/sbom/$name.syft.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] || [ ! -s "$OUT_DIR/sbom/$name.cdx.json" ] || [ ! -s "$OUT_DIR/sbom/$name.spdx.json" ]; then
        echo "syft failed for $image (exit $rc), see $OUT_DIR/sbom/$name.syft.log" >&2
        status=1
        continue
    fi
    # CycloneDX components include one entry per file as well as the packages; count
    # them apart. SPDX lists packages only here, and its first package is the image
    # itself, so subtract it.
    cdx=$(jq '[.components[]? | select(.type != "file")] | length' "$OUT_DIR/sbom/$name.cdx.json")
    cdx_files=$(jq '[.components[]? | select(.type == "file")] | length' "$OUT_DIR/sbom/$name.cdx.json")
    spdx=$(jq '([.packages[]?] | length) - 1' "$OUT_DIR/sbom/$name.spdx.json")
    printf '%-32s %9s %9s %9s\n' "${name:0:32}" "$cdx" "$cdx_files" "$spdx"
    if [ "$cdx" -eq 0 ]; then
        echo "warning: empty SBOM for $image" >&2
        status=1
    fi
done

echo "scanner: $SYFT_IMAGE, platform: $PLATFORM, date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "files:   $OUT_DIR/sbom/"
exit "$status"
