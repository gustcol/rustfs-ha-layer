#!/usr/bin/env bash
# Install kind and kubectl at the versions pinned in tools/lint/versions.conf into DIR (default
# ./.bin under the current directory), checking each download against the pinned SHA-256.
#
#   tools/ci/install-kind.sh [DIR]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lint/versions.conf
. "${here}/../lint/versions.conf"
dir="${1:-${PWD}/.bin}"
arch="$(uname -m)"
[[ "${arch}" == x86_64 ]] || { echo "install-kind: the pinned checksums are for linux/amd64, this is ${arch}" >&2; exit 2; }
mkdir -p "${dir}"

fetch() { # fetch NAME URL SHA256
  local tmp
  tmp="$(mktemp)"
  curl -fsSL --retry 3 -o "${tmp}" "$2"
  if [[ "$(sha256sum "${tmp}" | cut -d' ' -f1)" != "$3" ]]; then
    echo "install-kind: checksum of $1 does not match the pin" >&2
    rm -f "${tmp}"
    exit 1
  fi
  install -m 0755 "${tmp}" "${dir}/$1"
  rm -f "${tmp}"
}

fetch kind "https://github.com/kubernetes-sigs/kind/releases/download/${KIND_VERSION}/kind-linux-amd64" "${KIND_SHA256}"
fetch kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" "${KUBECTL_SHA256}"
"${dir}/kind" version
"${dir}/kubectl" version --client
