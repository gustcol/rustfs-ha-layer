#!/usr/bin/env bash
# shellcheck disable=SC2029  # expanding the remote directory name on the client side is intended
# Deploy or remove the two-site profile on two servers, driven from a workstation.
#   deploy.sh up       generate TLS, copy files, create credentials, start both sites and both relays
#   deploy.sh down     remove everything created on both servers
#
# Environment: see lib.sh. Also TLS_LOCAL (where the CA and leaf keys are generated, default ./tls-out).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
: "${LAN_IP_A:?set LAN_IP_A}"
: "${LAN_IP_B:?set LAN_IP_B}"
TLS_LOCAL=${TLS_LOCAL:-./tls-out}
compose_dir=$(cd "$here/.." && pwd)

push_tree() { # HOST
  local host=$1
  ssh "${SSH_OPTS[@]}" "$host" "mkdir -p \"\$HOME/$REMOTE_DIR\"/{scripts,compose,tls,creds,apparmor} && chmod 700 \"\$HOME/$REMOTE_DIR\" \"\$HOME/$REMOTE_DIR/creds\" \"\$HOME/$REMOTE_DIR/tls\""
  COPYFILE_DISABLE=1 tar -C "$here" -cf - --exclude '__pycache__' . |
    ssh "${SSH_OPTS[@]}" "$host" "tar -C \"\$HOME/$REMOTE_DIR/scripts\" -xf -"
  COPYFILE_DISABLE=1 tar -C "$compose_dir" -cf - compose.site-a.yml compose.site-b.yml compose.kms-a.yml compose.kms-b.yml policies |
    ssh "${SSH_OPTS[@]}" "$host" "tar -C \"\$HOME/$REMOTE_DIR/compose\" -xf -"
  COPYFILE_DISABLE=1 tar -C "$compose_dir/apparmor" -cf - rustfs-hardening-default |
    ssh "${SSH_OPTS[@]}" "$host" "tar -C \"\$HOME/$REMOTE_DIR/apparmor\" -xf -"
}

push_tls() { # HOST SITE
  local host=$1 site=$2
  ssh "${SSH_OPTS[@]}" "$host" "umask 077; cat > \"\$HOME/$REMOTE_DIR/tls/ca.crt\"" <"$TLS_LOCAL/ca.crt"
  ssh "${SSH_OPTS[@]}" "$host" "umask 077; cat > \"\$HOME/$REMOTE_DIR/tls/site-$site.crt\"" <"$TLS_LOCAL/site-$site.crt"
  ssh "${SSH_OPTS[@]}" "$host" "umask 077; cat > \"\$HOME/$REMOTE_DIR/tls/site-$site.key\"" <"$TLS_LOCAL/site-$site.key"
}

copy_creds() { # copy B's credential files to the driver host without printing them
  local f
  for f in b-root b-app b-repl; do
    ssh "${SSH_OPTS[@]}" "$HOST_B" "cat \"\$HOME/$REMOTE_DIR/creds/$f.env\"" |
      ssh "${SSH_OPTS[@]}" "$HOST_A" "umask 077; cat > \"\$HOME/$REMOTE_DIR/creds/$f.env\""
  done
}

up() {
  if [ ! -f "$TLS_LOCAL/ca.crt" ]; then
    "$here/gen-tls.sh" "$TLS_LOCAL" "$LAN_IP_A" "$LAN_IP_B" "$RELAY_GW"
  fi
  push_tree "$HOST_A"
  push_tree "$HOST_B"
  push_tls "$HOST_A" a
  push_tls "$HOST_B" b
  ra env "APPARMOR_PROFILE=${APPARMOR_PROFILE_A:-rustfs-hardening-default}" \
    scripts/server/prepare-site.sh a "$LAN_IP_A" "$LAN_IP_A" "$LAN_IP_B" "$RELAY_GW"
  rb env "APPARMOR_PROFILE=${APPARMOR_PROFILE_B:-rustfs-hardening-default}" \
    scripts/server/prepare-site.sh b "$LAN_IP_B" "$LAN_IP_A" "$LAN_IP_B" "$RELAY_GW"
  copy_creds
  # load the confined profile on each host before the containers start
  [ "${APPARMOR_PROFILE_A:-rustfs-hardening-default}" = rustfs-hardening-default ] && ra scripts/server/apparmor-load.sh load
  [ "${APPARMOR_PROFILE_B:-rustfs-hardening-default}" = rustfs-hardening-default ] && rb scripts/server/apparmor-load.sh load
  ra bash -c "printf 'LISTEN_HOST=%s\nLISTEN_PORT=%s\nTARGET_HOST=%s\nTARGET_PORT=%s\n' '$RELAY_GW' '$RELAY_PORT_A' '$LAN_IP_B' '$S3_PORT' > etc/relay.env"
  rb bash -c "printf 'LISTEN_HOST=%s\nLISTEN_PORT=%s\nTARGET_HOST=%s\nTARGET_PORT=%s\n' '$RELAY_GW' '$RELAY_PORT_B' '$LAN_IP_A' '$S3_PORT' > etc/relay.env"
  site_ctl a up
  site_ctl b up
  relay_ctl a start
  relay_ctl b start
  log "both sites up"
}

down() {
  ra scripts/server/cleanup-site.sh a "${1:-}" || true
  rb scripts/server/cleanup-site.sh b "${1:-}" || true
}

case "${1:-}" in
  up) up ;;
  sync)
    push_tree "$HOST_A"
    push_tree "$HOST_B"
    ;;
  down) down "${2:-}" ;;
  *) echo "usage: deploy.sh up|sync|down [--keep-results]" >&2; exit 2 ;;
esac
