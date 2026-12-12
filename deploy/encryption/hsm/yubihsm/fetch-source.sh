#!/usr/bin/env bash
# Download the yubihsm-shell source release, check its OpenPGP signature against Yubico's
# published release keys and check the pinned SHA-256. The image build repeats the checksum.
# Output: src/yubihsm-shell-<version>.tar.gz (untrusted until both checks pass; removed if not).
set -euo pipefail
VERSION="${YUBIHSM_SHELL_VERSION:-2.6.0}"
SHA256="${YUBIHSM_SHELL_SHA256:-a9abae536270fe5466bb7ddbbbd517eca77119fa7f8950816b53666e42c7093b}"
# Fingerprints from https://developers.yubico.com/Software_Projects/Software_Signing.html
# (the 2.6.0 release is signed by a signing subkey of the third key in this list).
KEYS=(
  0A3B0262BCA1705307D5FF06BCA00FD4B2168C0A 20EE325B86A81BCBD3E56798F04367096FBA95E8
  B70D62AA6A31AD6B9E4F9F4BDC8888925D25CA7A B6042E2BD1FDBC2BCA8588B2FF8D3B45B7B875A9
  57A9DEED4C6D962A923BB691816F3ED99921835E 268583B64786F50F807456DA8CED3A80D41C0DCB
  1D7308B0055F5AEF36944A8F27A9C24D9588EA0F
)
SIGNER_PRIMARY=1D7308B0055F5AEF36944A8F27A9C24D9588EA0F
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${HERE}/src"
F="yubihsm-shell-${VERSION}.tar.gz"
mkdir -p "${OUT}"
printf "*\n!.gitignore\n" >"${OUT}/.gitignore"
GNUPGHOME="$(mktemp -d)"; export GNUPGHOME
trap 'rm -rf "${GNUPGHOME}"' EXIT
curl -fsSL -o "${OUT}/${F}" "https://developers.yubico.com/yubihsm-shell/Releases/${F}"
curl -fsSL -o "${OUT}/${F}.sig" "https://developers.yubico.com/yubihsm-shell/Releases/${F}.sig"
for k in "${KEYS[@]}"; do
  curl -fsSL "https://keys.openpgp.org/vks/v1/by-fingerprint/${k}" | gpg --batch --import >/dev/null 2>&1 || true
done
# The signature is made by a subkey; the primary must be one of the published fingerprints.
STATUS="$(gpg --batch --status-fd 1 --verify "${OUT}/${F}.sig" "${OUT}/${F}" 2>/dev/null || true)"
if ! grep -q "^\[GNUPG:\] VALIDSIG .* ${SIGNER_PRIMARY}$" <<<"${STATUS}"; then
  rm -f "${OUT}/${F}"; echo "signature check failed" >&2; exit 1
fi
if [ "$(sha256sum "${OUT}/${F}" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "${OUT}/${F}" | cut -d' ' -f1)" != "${SHA256}" ]; then
  rm -f "${OUT}/${F}"; echo "checksum mismatch" >&2; exit 1
fi
echo "ok: ${F} signature (primary ${SIGNER_PRIMARY}) and sha256 verified"
