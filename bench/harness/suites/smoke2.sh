# shellcheck shell=bash
# shellcheck disable=SC2034 # sourced by paired.sh, which reads these variables
# Short check of the TLS, connection, handshake, KMS delay, hardening and Transit paths. Not a result.
USE_KMS=1
TRANSIT=1
KMS_DELAYS="5"
VARIANTS=(
    none:plain:none:strict:direct:off
    hyb:tls-hybrid:sse-s3:strict:direct:off
    cls:tls-classical:none:strict:direct:off
    d5:plain:sse-s3:strict:proxy5:off
    hard:plain:sse-s3:strict:direct:on
)
CELLS=(
    "warp put 4KiB 16 none,hyb,cls,d5,hard"
    "creq get 4KiB 16 none,cls,hyb"
    "hs hsfull 1KiB 16 cls,hyb"
    "hs hsres 1KiB 16 cls,hyb"
)
