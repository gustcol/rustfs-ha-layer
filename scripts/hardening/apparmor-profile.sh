#!/usr/bin/env bash
# Load, unload or inspect the AppArmor profile used on hosts where docker-default blocks unix sockets.
#
#   apparmor-profile.sh load      load or replace the profile in the kernel (needs root)
#   apparmor-profile.sh unload    remove it again (needs root; no container may be using it)
#   apparmor-profile.sh status    is it loaded, and does the stock docker-default profile allow unix sockets
#   apparmor-profile.sh needed    exit 0 if the stock docker-default profile blocks unix sockets on this host
#
# The profile is the stock Docker profile plus one allow rule, see
# deploy/hardening/apparmor/rustfs-hardening-default. The change is to the kernel's
# loaded policy only: no daemon configuration, no files under /etc. A reboot drops it unless you
# also install the file under /etc/apparmor.d.
#
# `needed` runs a throwaway container from the pinned RustFS image under the default profile
# and checks whether the server can create the tokio runtime (a unix socket pair).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$here/common.sh"

profile_file="$REPO_ROOT/deploy/hardening/apparmor/rustfs-hardening-default"
name=rustfs-hardening-default
image=${RUSTFS_IMAGE:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}

loaded() { grep -q "^$name " /sys/kernel/security/apparmor/profiles 2> /dev/null; }

case "${1:-}" in
    load)
        need apparmor_parser
        apparmor_parser -r -W "$profile_file"
        loaded && echo "loaded $name"
        ;;
    unload)
        need apparmor_parser
        apparmor_parser -R "$profile_file"
        ! loaded && echo "unloaded $name"
        ;;
    status)
        if loaded; then echo "$name: loaded"; else echo "$name: not loaded"; fi
        if "$0" needed > /dev/null 2>&1; then echo "stock docker-default blocks unix sockets on this host: yes"; else echo "stock docker-default blocks unix sockets on this host: no"; fi
        ;;
    needed)
        need docker
        # An unprivileged socketpair() from the image's busybox would be simpler, but busybox has no
        # applet for it. Starting the server is the real test: it fails within a second if blocked.
        out=$(docker run --rm --pull never --entrypoint sh "$image" -c \
            'timeout 8 /usr/bin/rustfs --address 127.0.0.1:19999 --access-key aaaaaaaa --secret-key bbbbbbbbbbbb /tmp/x 2>&1 | head -n 20' 2>&1 || true)
        if grep -q "failed to create UnixStream" <<< "$out"; then exit 0; fi
        exit 1
        ;;
    -h | --help | "") sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command: $1" ;;
esac
