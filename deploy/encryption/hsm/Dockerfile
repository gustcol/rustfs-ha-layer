# OpenBao build with PKCS#11 support, plus SoftHSM2 (a software HSM) and pkcs11-tool.
# Test image only: SoftHSM2 keeps its keys in files, so it proves the seal mechanics, not
# hardware protection. The base image is the upstream openbao-hsm image pinned by digest.
ARG OPENBAO_HSM_IMAGE
FROM ${OPENBAO_HSM_IMAGE}
USER root
RUN apk add --no-cache softhsm opensc
USER openbao
