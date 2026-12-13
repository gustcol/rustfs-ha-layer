# shellcheck shell=bash
# shellcheck disable=SC2034 # sourced by paired.sh, which reads these variables
# Short check that the machinery works. Not a result.
USE_KMS=1
VARIANTS=(
    none:plain:none:strict:direct:off
    sse-s3:plain:sse-s3:strict:direct:off
    sse-c:plain:sse-c:strict:direct:off
)
CELLS=(
    "warp put 4KiB 16 none,sse-s3,sse-c"
    "warp get 4KiB 16 none,sse-s3,sse-c"
)
