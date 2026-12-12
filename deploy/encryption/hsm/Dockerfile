# OpenBao plus SoftHSM2 (a software HSM) and pkcs11-tool. The base is either the standard
# OpenBao 2.7+ image (pkcs11 seal through the kms-pkcs11 plugin) or the discontinued 2.6
# openbao-hsm build (pkcs11 seal built in); hsm-seal.sh picks it from ENC_HSM_SEAL.
# Test image only: SoftHSM2 keeps its keys in files, so it proves the seal mechanics, not
# hardware protection. Both base images are pinned by digest in .env.
ARG OPENBAO_HSM_IMAGE
FROM ${OPENBAO_HSM_IMAGE}
USER root
# Alpine package versions are pinned to what Alpine 3.24 (the release of the pinned base image)
# provides: softhsm 2.7.0-r0 and opensc 0.26.1-r0. If the base image digest changes to another
# Alpine release, update the versions with it.
RUN apk add --no-cache softhsm=2.7.0-r0 opensc=0.26.1-r0
# Plugin directory owned by the OpenBao user, so a fresh named volume inherits that owner.
RUN mkdir -p /openbao/plugins && chown openbao:openbao /openbao/plugins && chmod 750 /openbao/plugins
USER openbao
