#!/usr/bin/env bash
# Generate .env (RustFS credentials) and the Grafana password secret for the demo stack.
# Safe to re-run: existing values are kept.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p secrets
if [ ! -f .env ]; then
  ( umask 077
    echo "RUSTFS_ACCESS_KEY=$(openssl rand -hex 12)"
    echo "RUSTFS_SECRET_KEY=$(openssl rand -hex 24)" ) > .env
  chmod 600 .env
fi
if [ ! -f secrets/grafana_admin_password ]; then
  ( umask 077; openssl rand -hex 16 > secrets/grafana_admin_password )
  # Grafana runs as uid 472. As root, hand the file over and keep it 0400; otherwise make it
  # readable so the container can use it.
  if [ "$(id -u)" = 0 ]; then chown 472:0 secrets/grafana_admin_password; else chmod 0644 secrets/grafana_admin_password; fi
fi
echo prepared
