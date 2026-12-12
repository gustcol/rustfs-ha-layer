#!/usr/bin/env bash
# Report what signature and attestation material exists for the pinned images.
#
# The script looks at what is really attached to the digest:
#   1. cosign tree: cosign signatures, attestations and SBOM tags/referrers
#   2. the image index: BuildKit attestation manifests (SLSA provenance, SBOM)
#   3. the OCI referrers API (Docker Hub only; other registries are skipped)
# and prints one verdict per image:
#   SIGNED                 a cosign signature artifact exists for the digest
#   NOT SIGNED             no cosign signature artifact exists
#   ATTESTATIONS PRESENT   in-toto statements are attached (may be unsigned)
#
# `cosign verify` needs an expected identity. It only runs when the identity is
# supplied (flags or env), and the supplied identity must come from upstream
# documentation. Nothing is guessed. A failed verification exits non-zero;
# "nothing published" is reported and exits 0.
#
# Exit codes: 0 report written (and any requested verification passed),
#             1 a requested cosign verification failed,
#             2 usage error or a required tool is missing.
set -euo pipefail

DEFAULT_RUSTFS_IMAGE="rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c"
DEFAULT_HAPROXY_IMAGE="haproxy:3.0.30-alpine@sha256:d2b3567d836f3b7d174edb6d6f611ed5308e7966e53a9cd9a597e0415a298efd"

PLATFORM="linux/amd64"
CERT_IDENTITY="${COSIGN_CERT_IDENTITY:-}"
CERT_ISSUER="${COSIGN_CERT_OIDC_ISSUER:-}"
OUT_DIR=""

usage() {
    cat << EOF
Usage: $(basename "$0") [options] [IMAGE...]

Check whether the images carry cosign signatures or attestations and report it.

Images come from, in order: the arguments, then the env vars RUSTFS_IMAGE and
HAPROXY_IMAGE, then the built-in pinned defaults.

Options:
  --out DIR              Also write the report to DIR/signature-report.txt.
  --platform P           Platform whose attestations are inspected (default: linux/amd64).
  --cert-identity ID     Expected signer identity. Only use a value that upstream
                         documents. Also read from COSIGN_CERT_IDENTITY.
  --cert-oidc-issuer URL Expected OIDC issuer for that identity. Also read from
                         COSIGN_CERT_OIDC_ISSUER.
  -h, --help             Show this help.

With both identity and issuer set, \`cosign verify\` runs for every image and a
failure makes the script exit 1. Without them, no verification is attempted and
the script says so.

Requires: docker (with buildx), cosign, jq, curl.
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
        --cert-identity)
            [ $# -ge 2 ] || die "--cert-identity needs a value"
            CERT_IDENTITY="$2"
            shift 2
            ;;
        --cert-oidc-issuer)
            [ $# -ge 2 ] || die "--cert-oidc-issuer needs a value"
            CERT_ISSUER="$2"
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

for c in docker cosign jq curl; do
    command -v "$c" > /dev/null 2>&1 || die "missing required command: $c"
done
docker buildx version > /dev/null 2>&1 || die "docker buildx is required"

if { [ -n "$CERT_IDENTITY" ] && [ -z "$CERT_ISSUER" ]; } || { [ -z "$CERT_IDENTITY" ] && [ -n "$CERT_ISSUER" ]; }; then
    die "set both the identity and the OIDC issuer, or neither"
fi

# Repository part of an image reference: drop the digest and the tag.
repo_of() {
    local r="${1%%@*}"
    local last="${r##*/}"
    case "$last" in
        *:*) r="${r%:*}" ;;
    esac
    printf '%s\n' "$r"
}

# Docker Hub referrers query (OCI distribution API). Prints the number of
# referrers, or "skipped" for other registries. Anonymous pull token only.
referrers_count() {
    local image="$1" repo digest first host token body
    repo=$(repo_of "$image")
    digest="${image#*@}"
    [ "$digest" != "$image" ] || {
        echo "skipped (no digest in reference)"
        return 0
    }
    first="${repo%%/*}"
    case "$first" in
        *.* | *:* | localhost)
            host="$first"
            ;;
        *)
            host="docker.io"
            ;;
    esac
    if [ "$host" != "docker.io" ]; then
        echo "skipped (registry $host)"
        return 0
    fi
    case "$repo" in
        */*) ;;
        *) repo="library/$repo" ;;
    esac
    repo="${repo#docker.io/}"
    token=$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" | jq -r '.token') || {
        echo "skipped (token request failed)"
        return 0
    }
    body=$(curl -fsS -H "Authorization: Bearer $token" "https://registry-1.docker.io/v2/$repo/referrers/$digest") || {
        echo "skipped (referrers API not available)"
        return 0
    }
    printf '%s\n' "$body" | jq -r '.manifests | length'
}

report=""
emit() {
    printf '%s\n' "$*"
    report+="$*"$'\n'
}

status=0
for image in "${images[@]}"; do
    repo=$(repo_of "$image")
    emit "== $image"

    index_digest=$(docker buildx imagetools inspect "$image" --format '{{.Manifest.Digest}}' 2> /dev/null || true)
    emit "index digest:        ${index_digest:-unknown}"

    # 1. cosign artifacts (signature, attestation and SBOM tags/referrers).
    tree=$(cosign tree "$image" 2>&1 || true)
    cosign_sig=0
    cosign_other=0
    if grep -q 'No Supply Chain Security Related Artifacts' <<< "$tree"; then
        emit "cosign tree:         no signatures, attestations or SBOM artifacts found"
    else
        grep -q 'Signatures for an image tag' <<< "$tree" && cosign_sig=1
        grep -qE 'Attestations for an image tag|SBOMs for an image tag' <<< "$tree" && cosign_other=1
        emit "cosign tree:         signature=$cosign_sig other(attestation/sbom)=$cosign_other"
    fi

    # 2. BuildKit attestation manifests inside the image index.
    raw=$(docker buildx imagetools inspect "$image" --raw 2> /dev/null || true)
    att_count=0
    pred_types=""
    signed_envelope=0
    if [ -n "$raw" ] && printf '%s' "$raw" | jq -e '.manifests' > /dev/null 2>&1; then
        att_count=$(printf '%s' "$raw" | jq '[.manifests[] | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest")] | length')
        arch="${PLATFORM#*/}"
        arch="${arch%%/*}"
        plat_digest=$(printf '%s' "$raw" | jq -r --arg os "${PLATFORM%%/*}" --arg arch "$arch" \
            '[.manifests[] | select(.platform.os == $os and .platform.architecture == $arch)][0].digest // ""')
        if [ -n "$plat_digest" ]; then
            att_digest=$(printf '%s' "$raw" | jq -r --arg d "$plat_digest" \
                '[.manifests[] | select(.annotations["vnd.docker.reference.digest"] == $d)][0].digest // ""')
            if [ -n "$att_digest" ]; then
                att_manifest=$(docker buildx imagetools inspect "$repo@$att_digest" --raw 2> /dev/null || true)
                pred_types=$(printf '%s' "$att_manifest" | jq -r '[.layers[]?.annotations["in-toto.io/predicate-type"] // "unknown"] | join(", ")' 2> /dev/null || true)
                if printf '%s' "$att_manifest" | jq -e '[.layers[]?.mediaType | select(test("dsse"; "i"))] | length > 0' > /dev/null 2>&1; then
                    signed_envelope=1
                fi
            fi
        fi
        emit "attestation manifests in index: $att_count (all platforms)"
        emit "attestations for $PLATFORM: ${pred_types:-none found}"
        if [ -n "$pred_types" ]; then
            if [ "$signed_envelope" -eq 1 ]; then
                emit "attestation format:  DSSE envelope (signed)"
            else
                emit "attestation format:  plain in-toto statements (application/vnd.in-toto+json), no signature envelope"
            fi
        fi
        # Builder identity recorded in the provenance, if any. This is a claim
        # written at build time, not a verified fact.
        prov=$(docker buildx imagetools inspect "$image" --format '{{json .Provenance}}' 2> /dev/null || true)
        builder=$(printf '%s' "$prov" | jq -r --arg p "$PLATFORM" \
            '.[$p].SLSA | (.runDetails.builder.id // .builder.id // empty)' 2> /dev/null || true)
        [ -n "$builder" ] && emit "provenance builder id: $builder (unverified claim)"
    else
        emit "image index:         not an index or not readable; no attestation manifests checked"
    fi

    # 3. OCI referrers.
    ref=$(referrers_count "$image")
    emit "OCI referrers:       $ref"

    # Optional verification with an explicitly supplied identity.
    verify_result="not attempted (no upstream-documented identity supplied)"
    if [ -n "$CERT_IDENTITY" ]; then
        if cosign verify \
            --certificate-identity "$CERT_IDENTITY" \
            --certificate-oidc-issuer "$CERT_ISSUER" \
            "$image" > /dev/null 2>&1; then
            verify_result="PASSED for identity $CERT_IDENTITY"
        else
            verify_result="FAILED for identity $CERT_IDENTITY"
            status=1
        fi
    fi
    emit "cosign verify:       $verify_result"

    verdicts=()
    if [ "$cosign_sig" -eq 1 ]; then
        verdicts+=("SIGNED")
    else
        verdicts+=("NOT SIGNED")
    fi
    if [ -n "$pred_types" ] || [ "$cosign_other" -eq 1 ]; then
        verdicts+=("ATTESTATIONS PRESENT")
    fi
    emit "verdict:             $(
        IFS=';'
        printf '%s' "${verdicts[*]}" | sed 's/;/; /g'
    )"
    emit ""
done

if [ -n "$OUT_DIR" ]; then
    mkdir -p "$OUT_DIR"
    {
        echo "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "cosign: $(cosign version 2> /dev/null | grep -i '^GitVersion' | awk '{print $2}')"
        echo
        printf '%s' "$report"
    } > "$OUT_DIR/signature-report.txt"
fi

if [ "$status" -eq 0 ] && [ -z "$CERT_IDENTITY" ]; then
    echo "Note: no signature identity is documented upstream for these images, so no signature was verified."
    echo "      A NOT SIGNED verdict is a finding about upstream, not a failure of this check."
fi
exit "$status"
