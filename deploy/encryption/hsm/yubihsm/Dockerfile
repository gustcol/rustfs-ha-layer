# Standard OpenBao 2.7 image (the pkcs11 seal is the kms-pkcs11 plugin, pulled at first start, see
# run.sh) + the YubiHSM PKCS#11 module built from Yubico's signed source release
# (multi-stage; nothing from the host is mounted) + SoftHSM2 for the dry run + pkcs11-tool.
# One build-only patch: cmake/SecurityFlags.cmake adds -pie to the shared-library link, which
# fails on musl ("undefined reference to main"); that single line is removed. GCC 15 flags string initializers in the project's own test sources
# (-Werror), so that one warning is not treated as an error; the tests are not installed.
# Build context: this directory, with src/yubihsm-shell-<version>.tar.gz from fetch-source.sh.
ARG OPENBAO_IMAGE=openbao/openbao:2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9
ARG ALPINE_IMAGE=alpine:3.24.4
FROM ${ALPINE_IMAGE} AS build
ARG YUBIHSM_SHELL_VERSION=2.6.0
ARG YUBIHSM_SHELL_SHA256=a9abae536270fe5466bb7ddbbbd517eca77119fa7f8950816b53666e42c7093b
RUN apk add --no-cache build-base cmake pkgconf bash openssl-dev libedit-dev libusb-dev curl-dev \
      pcsc-lite-dev gengetopt help2man
COPY src/yubihsm-shell-${YUBIHSM_SHELL_VERSION}.tar.gz /src/ys.tar.gz
RUN echo "${YUBIHSM_SHELL_SHA256}  /src/ys.tar.gz" | sha256sum -c - \
 && mkdir /src/ys && tar -xzf /src/ys.tar.gz -C /src/ys --strip-components=1 \
 && sed -i '/CMAKE_SHARED_LINKER_FLAGS .*-pie"/d' /src/ys/cmake/SecurityFlags.cmake \
 && cmake -S /src/ys -B /src/build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/opt/yubihsm \
      -DCMAKE_INSTALL_LIBDIR=lib -DWITHOUT_MANPAGES=ON "-DCMAKE_C_FLAGS=-I/usr/include/PCSC -Wno-error=unterminated-string-initialization" \
 && cmake --build /src/build -j2 && cmake --install /src/build
COPY stackshim.c /src/stackshim.c
RUN gcc -O2 -shared -fPIC -o /opt/yubihsm/lib/stackshim.so /src/stackshim.c -ldl

FROM ${OPENBAO_IMAGE}
USER root
RUN apk add --no-cache softhsm opensc libedit libusb libcurl pcsc-lite-libs socat curl
COPY --from=build /opt/yubihsm /opt/yubihsm
# Plugin directory owned by the OpenBao user, so a fresh named volume inherits that owner.
RUN mkdir -p /openbao/plugins && chown openbao:openbao /openbao/plugins && chmod 750 /openbao/plugins
# libyubihsm loads its HTTP backend with dlopen, which needs the library directory on the path.
ENV YUBIHSM_PKCS11_MODULE=/opt/yubihsm/lib/pkcs11/yubihsm_pkcs11.so \
    LD_LIBRARY_PATH=/opt/yubihsm/lib
USER openbao
