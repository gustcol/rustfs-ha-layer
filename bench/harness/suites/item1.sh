# shellcheck shell=bash
# shellcheck disable=SC2034 # sourced by paired.sh, which reads these variables
# Item 1: encryption at rest, single node, plain HTTP. none vs SSE-S3 (OpenBao Transit) vs SSE-C.
USE_KMS=1
VARIANTS=(
    none:plain:none:strict:direct:off
    sse-s3:plain:sse-s3:strict:direct:off
    sse-c:plain:sse-c:strict:direct:off
)
CELLS=()
for wl in put get; do for sz in 4KiB 1MiB 16MiB; do for c in 1 16 64; do
    CELLS+=("warp $wl $sz $c none,sse-s3,sse-c")
done; done; done
