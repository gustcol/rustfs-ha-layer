#!/usr/bin/env bash
# Reserve-space file for every node volume of the stack.
#
# RustFS 1.0.7 answers PUT and DELETE with 503 once a drive is full, so space cannot be freed through
# the API. The fix is to keep a file of known size on each drive, outside the object namespace. In an
# emergency "release" deletes it, DELETE through the API works again, and "create" restores it.
#
#   reserve-space.sh create  SIZE_MIB      write SIZE_MIB MiB of incompressible data per drive
#   reserve-space.sh release               delete the files (frees the space at once)
#   reserve-space.sh status                show size and free space per drive
#
# Environment: MITIG_PROJECT (default rustfs-ha-mitigated) names the volumes <project>-nodeN-data.
# MITIG_VOLUMES overrides the list (space separated). Random data is used on purpose: on a compressing
# file system (ZFS) zeros take no space and would reserve nothing.
set -euo pipefail

project=${MITIG_PROJECT:-rustfs-ha-mitigated}
volumes=${MITIG_VOLUMES:-"${project}-node0-data ${project}-node1-data ${project}-node2-data ${project}-node3-data"}
image=${MITIG_TOOLS_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}
name=.ha-reserve
action=${1:-}

run() {
  local vol=$1
  shift
  # shellcheck disable=SC2086  # APPARMOR_OPT is a list of options on purpose
  docker run --rm --user 10001:10001 --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    ${APPARMOR_OPT:---security-opt apparmor=rustfs-hardening-default} \
    --cpus 0.5 --memory 64m --memory-swap 64m --pids-limit 32 --network none \
    -v "$vol:/data" "$image" sh -c "$@"
}

case $action in
  create)
    mib=${2:?SIZE_MIB}
    case $mib in '' | *[!0-9]*) echo "SIZE_MIB must be a number" >&2; exit 2 ;; esac
    for v in $volumes; do
      echo "== $v"
      run "$v" "dd if=/dev/urandom of=/data/$name bs=1M count=$mib 2>&1 | tail -1; sync; chmod 600 /data/$name; df -k /data | tail -1"
    done
    ;;
  release)
    for v in $volumes; do
      echo "== $v"
      run "$v" "rm -f /data/$name; sync; df -k /data | tail -1"
    done
    ;;
  status)
    for v in $volumes; do
      echo "== $v"
      run "$v" "ls -l /data/$name 2>&1; df -k /data | tail -1"
    done
    ;;
  *)
    echo "usage: $0 create SIZE_MIB | release | status" >&2
    exit 2
    ;;
esac
