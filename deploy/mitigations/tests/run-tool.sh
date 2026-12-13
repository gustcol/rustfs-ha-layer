#!/usr/bin/env bash
# Run s3tool.py in a throwaway, hardened container on the stack network.
#   run-tool.sh NETWORK SECRETS_DIR ARGS...    (extra docker options in TOOL_DOCKER_OPTS)
# S3_ACCESS_KEY_HOST_FILE and S3_SECRET_KEY_HOST_FILE name other credential files than SECRETS_DIR/access_key.
# For https add to TOOL_DOCKER_OPTS: -e CANARY_SCHEME=https -e CANARY_CA_FILE=/ca.crt -v CA:/ca.crt:ro
set -euo pipefail
net=${1:?network}; secrets=${2:?secrets dir}; shift 2
here=$(cd "$(dirname "$0")" && pwd)
image=${MITIG_PYTHON_IMAGE:-python:3.12-alpine@sha256:bc21b0346f531d55bcf3759f1f03df668fa0f0ba6bb1f5fa50f395f9dd680ea7}
# shellcheck disable=SC2086  # TOOL_DOCKER_OPTS is a list of options on purpose
exec docker run --rm --network "$net" --user 10001:10001 --read-only --cap-drop ALL \
  --security-opt no-new-privileges:true ${APPARMOR_OPT:---security-opt apparmor=rustfs-hardening-default} \
  --cpus 1 --memory 256m --memory-swap 256m --pids-limit 128 \
  -e PYTHONDONTWRITEBYTECODE=1 -e S3_ENDPOINT="${S3_ENDPOINT:-rustfs:8080}" -e S3_BUCKET="${S3_BUCKET:-mitig-test}" \
  -v "${S3_ACCESS_KEY_HOST_FILE:-$secrets/access_key}:/run/secrets/access_key:ro" -v "${S3_SECRET_KEY_HOST_FILE:-$secrets/secret_key}:/run/secrets/secret_key:ro" \
  -v "$here:/t:ro" -v "$here/../canary:/canary:ro" -e CANARY_PY=/canary/canary.py \
  ${TOOL_DOCKER_OPTS:-} "$image" python -I -B /t/s3tool.py "$@"
