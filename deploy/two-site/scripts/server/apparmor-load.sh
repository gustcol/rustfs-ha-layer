#!/usr/bin/env bash
# Runs ON a server as root, or as a user with passwordless sudo. Loads the confined AppArmor profile used on hosts where
# the stock docker-default profile denies unix sockets (see compose files).
#   apparmor-load.sh load|status
set -euo pipefail
home=${TWOSITE_HOME:?TWOSITE_HOME}
file="$home/apparmor/rustfs-hardening-default"
name=rustfs-hardening-default
sudo=()
[ "$(id -u)" -eq 0 ] || sudo=(sudo -n)
case "${1:-status}" in
  load) "${sudo[@]}" apparmor_parser -r -W "$file" && echo "loaded $name" ;;
  status) if grep -q "^$name " /sys/kernel/security/apparmor/profiles 2>/dev/null; then echo loaded; else echo "not loaded"; fi ;;
  *) echo "usage: apparmor-load.sh load|status" >&2; exit 2 ;;
esac
