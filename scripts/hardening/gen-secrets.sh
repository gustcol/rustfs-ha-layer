#!/usr/bin/env bash
# Generate the credential files the hardening overrides mount as compose secrets.
#
#   gen-secrets.sh <directory>
#
# Creates:
#   <dir>/rustfs_access_key, rustfs_secret_key, haproxy_stats_password
#       read by the containers. Mode 0644 inside a 0700 directory: compose bind-mounts a
#       file secret with its host permissions (it ignores uid, gid and mode, and prints a
#       warning), and the container user (10001 or 99) is not the owner. The directory mode
#       is what keeps other host users out.
#   <dir>/client.env   mode 0600, for test clients (S3_ACCESS_KEY, S3_SECRET_KEY, STATS_PASSWORD)
#
# Values are random and are never printed. An existing directory is not overwritten.
set -euo pipefail

usage() {
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
    -h | --help | "") usage; exit 0 ;;
esac

dir=$1
if [ -e "$dir/rustfs_access_key" ]; then
    echo "refusing to overwrite existing secrets in $dir" >&2
    exit 1
fi

umask 077
mkdir -p "$dir"
chmod 700 "$dir"

rand() { openssl rand -hex "$1"; }

ak=$(rand 12)
sk=$(rand 24)
sp=$(rand 24)

printf '%s' "$ak" > "$dir/rustfs_access_key"
printf '%s' "$sk" > "$dir/rustfs_secret_key"
printf '%s' "$sp" > "$dir/haproxy_stats_password"
chmod 644 "$dir/rustfs_access_key" "$dir/rustfs_secret_key" "$dir/haproxy_stats_password"

# IAM master key for the base stacks (4e68ee654 and later): mode 0640, read by the container through its group.
if [ ! -s "$dir/iam_master_key" ]; then (umask 027; rand 32 > "$dir/iam_master_key"); fi
chmod 640 "$dir/iam_master_key"

printf 'S3_ACCESS_KEY=%s\nS3_SECRET_KEY=%s\nSTATS_PASSWORD=%s\n' "$ak" "$sk" "$sp" > "$dir/client.env"
chmod 600 "$dir/client.env"

echo "wrote 3 secret files, iam_master_key and client.env in $dir (values not shown)"
