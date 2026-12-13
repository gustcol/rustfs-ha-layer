# shellcheck shell=bash
# shellcheck disable=SC2034 # sourced by paired.sh, which reads these variables
# Item 4: durability mode (strict, relaxed, none) with and without SSE-S3, PUT at three sizes, c16.
USE_KMS=1
VARIANTS=(
    strict:plain:none:strict:direct:off
    relaxed:plain:none:relaxed:direct:off
    nosync:plain:none:none:direct:off
    strict-s3:plain:sse-s3:strict:direct:off
    relaxed-s3:plain:sse-s3:relaxed:direct:off
    nosync-s3:plain:sse-s3:none:direct:off
)
CELLS=()
for sz in 4KiB 1MiB 16MiB; do
    CELLS+=("warp put $sz 16 strict,relaxed,nosync,strict-s3,relaxed-s3,nosync-s3")
done
