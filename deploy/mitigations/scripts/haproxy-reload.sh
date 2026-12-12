#!/usr/bin/env bash
# Seamless HAProxy reload for the mitigated stack: check the new configuration, save the server
# state, reload through the master socket. Run it from the directory of the compose file, with the
# same -f files and environment you used for "up".
#
#   COMPOSE_FILES="-f docker-compose.mitigated.yaml" scripts/haproxy-reload.sh
set -euo pipefail

files=${COMPOSE_FILES:--f docker-compose.mitigated.yaml}
# shellcheck disable=SC2086  # COMPOSE_FILES is a list of options on purpose
compose() { docker compose $files "$@"; }

# 1. A bad configuration must never reach the master: "haproxy -c" on the file the container sees.
compose exec -T haproxy haproxy -c -q -f /usr/local/etc/haproxy/haproxy.cfg
# 2 and 3. Save the server state, then reload and wait for the result.
compose run --rm --no-deps -T reloader
