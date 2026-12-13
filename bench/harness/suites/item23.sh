# shellcheck shell=bash
# shellcheck disable=SC2034 # sourced by paired.sh, which reads these variables
# Items 2 and 3: TLS on the client hop (classical and hybrid key exchange) and the combined
# configuration (TLS hybrid plus SSE-S3), all against plain HTTP without encryption, at c16.
# Also the connection-per-request GET and the bare handshake rate (full and resumed).
USE_KMS=1
VARIANTS=(
    none:plain:none:strict:direct:off
    tls-classical:tls-classical:none:strict:direct:off
    tls-hybrid:tls-hybrid:none:strict:direct:off
    hybrid-s3:tls-hybrid:sse-s3:strict:direct:off
)
CELLS=()
for wl in put get; do for sz in 4KiB 1MiB 16MiB; do
    CELLS+=("warp $wl $sz 16 none,tls-classical,tls-hybrid,hybrid-s3")
done; done
for sz in 4KiB 1MiB; do
    CELLS+=("creq get $sz 16 none,tls-classical,tls-hybrid")
done
CELLS+=("hs hsfull 1KiB 64 tls-classical,tls-hybrid")
CELLS+=("hs hsres 1KiB 64 tls-classical,tls-hybrid")
