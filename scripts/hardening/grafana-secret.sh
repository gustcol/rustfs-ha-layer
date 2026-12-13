#!/usr/bin/env bash
# Prepare the Grafana admin password file for the hardening monitoring override
# (docker-compose.hardening.monitoring-grafana.yml): mode 0640 and a known group, so that the container can
# read it through group_add and nobody else in the container can.
#
#   GRAFANA_SECRET_GID=$(grafana-secret.sh <secrets/grafana_admin_password>)
#
# Why: Compose file secrets are bind mounts outside Swarm, so the uid, gid and mode of a `secrets:` entry
# are ignored and the container sees the host file as it is. The monitoring stack's prepare.sh makes the
# file 0644 when it runs as a regular user (safe on the host because its directory is 0700, but readable by
# every uid inside the container). This script tightens it to 0640 and prints the file's group id, which
# the override adds to Grafana's supplementary groups (the same method the base stacks use for the IAM key).
#
# It fails closed: when the mode cannot be set, or the result is not exactly 0640 with no access for
# others, it prints an error to stderr, prints nothing to stdout and exits 1, so the variable stays empty
# and the override (which requires it) refuses to start.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"

[ $# -eq 1 ] || die "usage: grafana-secret.sh <password file>"
f=$1
if [ ! -f "$f" ] || [ -L "$f" ]; then die "$f is not a regular file"; fi
[ -s "$f" ] || die "$f is empty"
chmod 0640 "$f" || die "cannot set mode 0640 on $f (is it owned by this user?)"
mode=$(stat -c %a "$f" 2> /dev/null || stat -f %Lp "$f")
gid=$(stat -c %g "$f" 2> /dev/null || stat -f %g "$f")
[ "$mode" = 640 ] || die "mode of $f is $mode after chmod, expected 640"
case "$gid" in '' | *[!0-9]*) die "cannot read the group id of $f" ;; esac
echo "$gid"
