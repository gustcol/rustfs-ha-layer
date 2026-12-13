#!/bin/sh
# Wrapper entrypoint for the RustFS image. Reads the IAM master key from a file and
# passes it to the server as RUSTFS_IAM_MASTER_KEY, then runs the command it was given
# (the Helm chart passes /usr/bin/rustfs). The compose stacks pass "--image-entrypoint", which
# stands for the image's own entrypoint script: /etc/rustfs/entrypoint.sh in 1.0.7, /entrypoint.sh in 1.0.4.
# The Helm chart carries a copy of this file in helm/rustfs-ha/files/. Keep the two identical.
#
# RustFS has no *_FILE variant for this key. Setting it in the compose "environment" would
# show it in "docker inspect". Here it only exists in the process environment of the server.
#
# With the key set, RustFS stores IAM users, service accounts and policies encrypted on the
# data drives. Without it they are written as plain JSON, secret keys included.
set -eu

key_file="${RUSTFS_IAM_MASTER_KEY_FILE:-/run/secrets/iam_master_key}"

if [ ! -r "$key_file" ]; then
  echo "iam-key-entrypoint: cannot read the IAM master key file $key_file" >&2
  exit 1
fi

key="$(cat "$key_file")"
# Same trimming RustFS applies to the value.
key="$(printf '%s' "$key" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"

if [ "${#key}" -lt 32 ]; then
  echo "iam-key-entrypoint: the IAM master key in $key_file is shorter than 32 characters; refusing to start" >&2
  exit 1
fi

RUSTFS_IAM_MASTER_KEY="$key"
export RUSTFS_IAM_MASTER_KEY
unset key key_file

if [ "${1:-}" = "--image-entrypoint" ]; then
  shift
  for entry in /etc/rustfs/entrypoint.sh /entrypoint.sh; do
    if [ -x "$entry" ]; then
      exec "$entry" "$@"
    fi
  done
  echo "iam-key-entrypoint: no image entrypoint found" >&2
  exit 1
fi
exec "$@"
