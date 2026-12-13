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

# The file holds one key per line. The first line is the current key. Further lines are previous keys, used
# only to read records that were written under them (key rotation); the server rewrites such a record under
# the current key the next time it reads it. Blank lines are ignored.
keys="$(tr -d '\r' < "$key_file" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' || true)"
key="$(printf '%s\n' "$keys" | sed -n '1p')"
old_keys="$(printf '%s\n' "$keys" | sed '1d' | tr '\n' ',' | sed 's/,$//')"

if [ -z "$key" ]; then
  echo "iam-key-entrypoint: the IAM master key file $key_file is empty; refusing to start" >&2
  exit 1
fi

printf '%s\n' "$keys" | while IFS= read -r line; do
  if [ "${#line}" -lt 32 ]; then
    echo "iam-key-entrypoint: a key in $key_file is shorter than 32 characters; refusing to start" >&2
    exit 1
  fi
done || exit 1

RUSTFS_IAM_MASTER_KEY="$key"
export RUSTFS_IAM_MASTER_KEY
if [ -n "$old_keys" ]; then
  RUSTFS_IAM_MASTER_KEY_OLD_KEYS="$old_keys"
  export RUSTFS_IAM_MASTER_KEY_OLD_KEYS
fi
unset key old_keys keys key_file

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
