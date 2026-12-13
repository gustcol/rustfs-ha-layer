#!/usr/bin/env bash
# Seamless HAProxy reload for the mitigated stack: check the new configuration, save the server
# state, reload through the master socket. Run it from the directory of the compose file, with the
# same -f files and environment you used for "up".
#
#   COMPOSE_FILES="-f docker-compose.mitigated.yaml" scripts/haproxy-reload.sh
#
# For another stack set COMPOSE_CMD (the whole command that runs docker compose for it, for example
# "./stack.sh compose distributed") and HAPROXY_CONFIG_FILES (the -f options HAProxy was started with).
set -euo pipefail

files=${COMPOSE_FILES:--f docker-compose.mitigated.yaml}
compose() {
  if [ -n "${COMPOSE_CMD:-}" ]; then
    # shellcheck disable=SC2086  # COMPOSE_CMD is a command with arguments on purpose
    $COMPOSE_CMD "$@"
  else
    # shellcheck disable=SC2086  # COMPOSE_FILES is a list of options on purpose
    docker compose $files "$@"
  fi
}
config_files=${HAPROXY_CONFIG_FILES:--f /usr/local/etc/haproxy/haproxy.cfg}

# 1. A bad configuration must never reach the master: "haproxy -c" on the file the container sees.
# shellcheck disable=SC2086  # config_files is a list of options on purpose
compose exec -T haproxy haproxy -c -q $config_files
# 2 and 3. Save the server state, then reload and wait for the result.
compose run --rm --no-deps -T reloader
