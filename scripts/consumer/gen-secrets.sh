#!/usr/bin/env bash
# Generate the credential files the consumer compose files mount as secrets.
#
#   gen-secrets.sh [--owner UID:GID] <directory>
#
# Creates, all with mode 0600 in a 0700 directory:
#   root_access_key, root_secret_key   RustFS root account; read by the node and by init only
#   app_access_key, app_secret_key     the application's restricted user; read by init and the application
#   iam_master_key                     encrypts the IAM records (users, secret keys) at rest; read by the nodes only
#   root.env, app.env                  the same values as S3_ACCESS_KEY / S3_SECRET_KEY lines, for test tools
#
# Compose bind-mounts a file secret with the host file's owner and mode, so the container user
# (10001 for RustFS and init) has to own the files. When run as root the files are chowned to
# 10001:10001 (or to --owner). When run as another user they stay with that user, and you must
# give them to the container user yourself or use --owner on a root run.
# Values are random and never printed. An existing directory with secrets is not overwritten.
set -euo pipefail

owner=${CONSUMER_UID:-10001}:${CONSUMER_GID:-10001}
while [ $# -gt 0 ]; do
    case "$1" in
        --owner) owner=$2; shift 2 ;;
        -h | --help | "") sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) break ;;
    esac
done
dir=${1:?usage: gen-secrets.sh [--owner UID:GID] <directory>}

if [ -e "$dir/root_access_key" ]; then
    echo "refusing to overwrite existing secrets in $dir" >&2
    exit 1
fi

umask 077
mkdir -p "$dir"
chmod 700 "$dir"

rand() { openssl rand -hex "$1"; }

root_ak=$(rand 12)
root_sk=$(rand 24)
app_ak=app$(rand 8)
app_sk=$(rand 20)
iam_key=$(rand 32)

printf '%s' "$root_ak" > "$dir/root_access_key"
printf '%s' "$root_sk" > "$dir/root_secret_key"
printf '%s' "$app_ak" > "$dir/app_access_key"
printf '%s' "$app_sk" > "$dir/app_secret_key"
printf '%s' "$iam_key" > "$dir/iam_master_key"
printf 'S3_ACCESS_KEY=%s\nS3_SECRET_KEY=%s\n' "$root_ak" "$root_sk" > "$dir/root.env"
printf 'S3_ACCESS_KEY=%s\nS3_SECRET_KEY=%s\n' "$app_ak" "$app_sk" > "$dir/app.env"
chmod 600 "$dir"/*

if [ "$(id -u)" -eq 0 ]; then
    chown "$owner" "$dir"/*
    echo "wrote 7 files in $dir, mode 0600, owner $owner (values not shown)"
else
    echo "wrote 7 files in $dir, mode 0600, owner $(id -un); give them to uid 10001 before starting the stack (values not shown)"
fi
