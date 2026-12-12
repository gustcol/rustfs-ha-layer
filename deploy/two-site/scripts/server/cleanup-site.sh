#!/usr/bin/env bash
# Runs ON a server. Removes everything this profile created for one site:
# the relay, the container, the project volumes and network, and the working
# directory (credentials, TLS keys, manifests). Only objects named
# rustfsha-twosite* are touched.
#   cleanup-site.sh SITE [--keep-results]
set -uo pipefail

site=${1:?site}
keep=${2:-}
home=${TWOSITE_HOME:?TWOSITE_HOME}

"$home/scripts/server/relay-ctl.sh" stop 2>/dev/null || true
if [ -f "$home/compose/compose.site-$site.yml" ]; then
  TWOSITE_HOME=$home "$home/scripts/server/site-ctl.sh" "$site" down 2>/dev/null || true
fi
docker rm -f "rustfsha-twosite-$site" "rustfsha-twosite-init-$site" 2>/dev/null || true
docker volume rm "rustfsha-twosite-$site-data" "rustfsha-twosite-$site-tls" "rustfsha-twosite-$site-logs" 2>/dev/null || true
docker network rm rustfsha-twosite-net 2>/dev/null || true

if [ "$keep" = "--keep-results" ]; then
  # shred-free removal of secrets only; keep manifests and results for collection
  rm -rf "${home:?}/creds" "${home:?}/tls" "${home:?}/etc"
else
  cd / && rm -rf "${home:?}"
fi
echo "site $site cleaned"
