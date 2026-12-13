# shellcheck shell=bash
# shellcheck disable=SC2034 # sourced by paired.sh, which reads these variables
# Item 5: KMS distance. SSE-S3 with a delay of 0, 1, 5 and 20 ms added between RustFS and the
# key server (TCP proxy), against no encryption. "direct" has no proxy; "d0" is the proxy with no
# delay, which shows what the proxy itself costs. Also OpenBao Transit alone (TRANSIT=1).
USE_KMS=1
TRANSIT=1
KMS_DELAYS="0 1 5 20"
VARIANTS=(
    none:plain:none:strict:direct:off
    direct:plain:sse-s3:strict:direct:off
    d0:plain:sse-s3:strict:proxy0:off
    d1:plain:sse-s3:strict:proxy1:off
    d5:plain:sse-s3:strict:proxy5:off
    d20:plain:sse-s3:strict:proxy20:off
)
CELLS=()
for wl in put get; do for sz in 4KiB 1MiB; do
    CELLS+=("warp $wl $sz 16 none,direct,d0,d1,d5,d20")
done; done
