#!/usr/bin/env bash
# Create the credential files the mitigated stack reads, random, mode 600:
#   access_key, secret_key               root credentials of the RustFS nodes (also read by canary-init)
#   canary_access_key, canary_secret_key the canary's own user, limited to the canary bucket
#   metrics_token                        bearer token for a metrics scraper (give it to Prometheus)
#   metrics_auth                         the same token as an "Bearer <token>" line, read by HAProxy (uid 99)
# Compose bind-mounts a file secret with the host file's owner and mode, so the container user
# (uid 10001, and 99 for metrics_auth) has to own the files. Run as root, or pass --owner with your
# own uid:gid and set the same user in a compose override.
#
#   prepare-secrets.sh DIR [--owner UID:GID]
set -euo pipefail

usage() { echo "usage: $0 DIR [--owner UID:GID]" >&2; exit 2; }

dir=${1:-}
[ -n "$dir" ] || usage
shift
owner=10001:10001
while [ $# -gt 0 ]; do
  case $1 in
    --owner) owner=${2:-}; [ -n "$owner" ] || usage; shift 2 ;;
    *) usage ;;
  esac
done

umask 077
mkdir -p "$dir"
chmod 700 "$dir"
for name in access_key secret_key canary_access_key canary_secret_key metrics_token; do
  file=$dir/$name
  if [ -s "$file" ]; then
    echo "keeping existing $name"
    continue
  fi
  case $name in
    access_key | canary_access_key) head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$file" ;;
    *) head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$file" ;;
  esac
  chmod 600 "$file"
done
# HAProxy reads the token from a pattern file: one line, "Bearer <token>". Rebuilt on every run so it
# always matches metrics_token.
printf 'Bearer %s\n' "$(cat "$dir/metrics_token")" > "$dir/metrics_auth"
chmod 600 "$dir/metrics_auth"
if [ "$(id -u)" = 0 ]; then
  chown "$owner" "$dir/access_key" "$dir/secret_key" "$dir/canary_access_key" "$dir/canary_secret_key" "$dir/metrics_token"
  chown 99:99 "$dir/metrics_auth"
elif [ "$owner" != "$(id -u):$(id -g)" ]; then
  echo "not root: files stay owned by $(id -un). The containers run as 10001:10001 (HAProxy as 99) and cannot read them." >&2
fi
echo "secrets ready in $dir"
