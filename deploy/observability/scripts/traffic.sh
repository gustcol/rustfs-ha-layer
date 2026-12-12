#!/usr/bin/env bash
# Generate a little S3 traffic through the demo HAProxy so the dashboards and
# fixtures have data. Usage: scripts/traffic.sh [ok|auth-fail|missing] [count]
# Reads credentials and ports from compose/.env.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
set -a
# shellcheck source=/dev/null
. "$here/../compose/.env"
set +a
mode="${1:-ok}"
count="${2:-30}"
base="http://127.0.0.1:${HAPROXY_A_PORT:-18080}"
# Credentials go into a private curl config file, not into curl arguments, so
# they never show up in the process list.
umask 077
cfg="$(mktemp)"
trap 'rm -f "$cfg"' EXIT
{
  printf 'user = "%s:%s"\n' "${RUSTFS_ACCESS_KEY}" "${RUSTFS_SECRET_KEY}"
  printf 'aws-sigv4 = "aws:amz:us-east-1:s3"\n'
  printf 'header = "x-amz-content-sha256: UNSIGNED-PAYLOAD"\n'
} > "$cfg"
sign=(--config "$cfg")

case "$mode" in
  ok)
    # The demo backends are two independent servers, so round robin alternates
    # between them. Write and read every object twice so both hold it.
    for _ in 1 2; do curl -s -o /dev/null "${sign[@]}" -X PUT "$base/demo" || true; done
    for i in $(seq 1 "$count"); do
      for _ in 1 2; do
        curl -s -o /dev/null "${sign[@]}" -X PUT --data-binary "object $i" "$base/demo/o$i"
      done
      for _ in 1 2; do curl -s -o /dev/null "${sign[@]}" "$base/demo/o$i"; done
    done ;;
  auth-fail)
    for _ in $(seq 1 "$count"); do curl -s -o /dev/null "$base/demo/o1"; done ;;
  missing)
    for _ in $(seq 1 "$count"); do curl -s -o /dev/null "${sign[@]}" "$base/demo/does-not-exist"; done ;;
  *) echo "unknown mode: $mode" >&2; exit 2 ;;
esac
