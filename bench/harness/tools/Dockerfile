# Load generators for the performance harness. Versions are pinned here; the resulting image ID is
# recorded in every run manifest. warp is built from source with a known Go toolchain because the
# Go version decides which TLS key-exchange groups the client offers.
FROM golang:1.25-alpine@sha256:1ae0735f00daffa3aaf1363a5184c0d2dc55c78e3db4ec70241cdac97bf84b59 AS warp
ARG WARP_VERSION=v1.8.2
RUN CGO_ENABLED=0 GOBIN=/out go install github.com/minio/warp@${WARP_VERSION} \
 && go version -m /out/warp > /out/warp.buildinfo \
 && go version >> /out/warp.buildinfo

FROM golang:1.25-alpine@sha256:1ae0735f00daffa3aaf1363a5184c0d2dc55c78e3db4ec70241cdac97bf84b59 AS connbench
COPY connbench /src
WORKDIR /src
RUN CGO_ENABLED=0 go build -trimpath -o /out/connbench .

FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
SHELL ["/bin/ash", "-o", "pipefail", "-c"]
ARG OHA_VERSION=v1.17.0
ARG OHA_SHA256=85c6eb98066b8c8bd513b2dd96fafd8f9863249ea653606bae1ca2e3a75c43d2
# Alpine packages are not version-pinned: the base image is pinned by digest, which fixes the
# package index at build time, and the resulting image ID is recorded in every run manifest.
# hadolint ignore=DL3018
RUN apk add --no-cache ca-certificates zstd curl openssl \
 && curl -fsSL -o /usr/local/bin/oha "https://github.com/hatoo/oha/releases/download/${OHA_VERSION}/oha-linux-amd64" \
 && echo "${OHA_SHA256}  /usr/local/bin/oha" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/oha
COPY --from=warp /out/warp /usr/local/bin/warp
COPY --from=warp /out/warp.buildinfo /etc/warp.buildinfo
COPY --from=connbench /out/connbench /usr/local/bin/connbench
