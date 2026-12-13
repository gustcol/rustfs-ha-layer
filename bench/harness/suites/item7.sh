# shellcheck shell=bash
# shellcheck disable=SC2034 # sourced by paired.sh, which reads these variables
# Item 7: container hardening on and off for the encrypted single node (SSE-S3), c16.
USE_KMS=1
VARIANTS=(
    hard-off:plain:sse-s3:strict:direct:off
    hard-on:plain:sse-s3:strict:direct:on
)
CELLS=()
for wl in put get; do for sz in 4KiB 1MiB 16MiB; do
    CELLS+=("warp $wl $sz 16 hard-off,hard-on")
done; done
