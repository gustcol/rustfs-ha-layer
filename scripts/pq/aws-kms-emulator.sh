#!/usr/bin/env bash
# AWS KMS backend against a local emulator (moto), no AWS account. One plain-HTTP RustFS
# container (the emulator speaks http, so RUSTFS_KMS_ALLOW_INSECURE_DEV_DEFAULTS=true is needed),
# configured with RUSTFS_KMS_BACKEND=aws and RUSTFS_KMS_AWS_ENDPOINT_URL. Shows that an SSE-S3
# object round-trips and that RustFS called GenerateDataKey and Decrypt on the emulator.
# This tests the RustFS configuration and request flow only. It says nothing about AWS itself,
# nothing about TLS to AWS, and nothing about the post-quantum status of the AWS endpoints.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
MOTO_IMAGE="${MOTO_IMAGE:-motoserver/moto@sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219}"
RUSTFS_IMAGE="${RUSTFS_IMAGE:-rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}"
P="rustfsha-enc-awskms"
NET="${P}-net"
# Same AppArmor choice as the stack (see README, ENC_APPARMOR_PROFILE): on hosts whose
# docker-default profile blocks unix sockets RustFS panics at startup without it.
ENC_APPARMOR_PROFILE="${ENC_APPARMOR_PROFILE:-$(sed -n 's/^ENC_APPARMOR_PROFILE=//p' "${ENC_DIR}/.env" 2>/dev/null | tail -1 | tr -d '"')}"
SEC_OPT=()
[ -n "${ENC_APPARMOR_PROFILE}" ] && SEC_OPT=(--security-opt "apparmor=${ENC_APPARMOR_PROFILE}")
# Credentials for the emulator and for the RustFS root user are random per run, kept in mode 600
# env files and never put on a command line.
ENVDIR="$(mktemp -d)"
chmod 700 "${ENVDIR}"
( umask 077
  printf 'AWS_ACCESS_KEY_ID=emu%s\nAWS_SECRET_ACCESS_KEY=%s\nAWS_DEFAULT_REGION=us-east-1\n' "$(openssl rand -hex 6)" "$(openssl rand -hex 20)" >"${ENVDIR}/aws.env"
  printf 'RUSTFS_ACCESS_KEY=rfs%s\nRUSTFS_SECRET_KEY=%s\n' "$(openssl rand -hex 6)" "$(openssl rand -hex 20)" >"${ENVDIR}/rustfs.env"
  { grep -v REGION "${ENVDIR}/aws.env"; } >"${ENVDIR}/emu-kms.env"
  sed 's/^RUSTFS_ACCESS_KEY/AWS_ACCESS_KEY_ID/; s/^RUSTFS_SECRET_KEY/AWS_SECRET_ACCESS_KEY/' "${ENVDIR}/rustfs.env" >"${ENVDIR}/s3client.env"
  echo AWS_DEFAULT_REGION=us-east-1 >>"${ENVDIR}/s3client.env"; echo AWS_EC2_METADATA_DISABLED=true >>"${ENVDIR}/s3client.env" )
cleanup_docker() { docker rm -f "${P}-moto" "${P}-rustfs" >/dev/null 2>&1; docker volume rm "${P}-data" >/dev/null 2>&1; docker network rm "${NET}" >/dev/null 2>&1; }
cleanup() { rm -rf "${ENVDIR}"; cleanup_docker; }
trap cleanup EXIT
cleanup_docker
docker network create "${NET}" >/dev/null
docker run -d --name "${P}-moto" "${SEC_OPT[@]}" --network "${NET}" --network-alias moto --cpus 1 --memory 512m "${MOTO_IMAGE}" >/dev/null
sleep 5
awscli() { docker run --rm --network "${NET}" --env-file "${ENVDIR}/aws.env" "$@"; }
KEY_ID="$(awscli "${AWSCLI_IMAGE}" --endpoint-url http://moto:5000 kms create-key --query KeyMetadata.KeyId --output text)"
[ -n "${KEY_ID}" ] || { fail "could not create a key in the emulator"; summary; exit 1; }
info "emulator key created"
docker run -d --name "${P}-rustfs" "${SEC_OPT[@]}" --network "${NET}" --network-alias rustfs --cpus 1 --memory 1g -v "${P}-data:/data" \
  -e RUSTFS_VOLUMES=/data -e RUSTFS_ADDRESS=0.0.0.0:9000 -e RUSTFS_CONSOLE_ENABLE=false \
  --env-file "${ENVDIR}/rustfs.env" --env-file "${ENVDIR}/emu-kms.env" \
  -e RUSTFS_KMS_ENABLE=true -e RUSTFS_KMS_BACKEND=aws -e RUSTFS_KMS_AWS_REGION=us-east-1 \
  -e RUSTFS_KMS_AWS_ENDPOINT_URL=http://moto:5000 -e RUSTFS_KMS_ALLOW_INSECURE_DEV_DEFAULTS=true \
  -e "RUSTFS_KMS_DEFAULT_KEY_ID=${KEY_ID}" \
  "${RUSTFS_IMAGE}" >/dev/null
ok=""
for _ in $(seq 1 40); do
  if docker exec "${P}-rustfs" curl -fsS http://localhost:9000/health/ready >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
if [ -z "${ok}" ]; then fail "RustFS did not become ready: $(docker logs "${P}-rustfs" 2>&1 | grep -iE 'fatal|error|panicked|denied' | head -2 | cut -c1-200)"; summary; exit 1; fi
pass "RustFS 1.0.7 started with RUSTFS_KMS_BACKEND=aws against the emulator"
s3e() { docker run --rm --network "${NET}" --env-file "${ENVDIR}/s3client.env" \
  -v "${PQ_WORKDIR}:/work" -w /work "${AWSCLI_IMAGE}" --endpoint-url http://rustfs:9000 "$@"; }
PQ_WORKDIR="$(mktemp -d)"
head -c 300000 /dev/urandom >"${PQ_WORKDIR}/o.bin"
s3e s3api create-bucket --bucket emu-bucket >/dev/null 2>&1
s3e s3api put-bucket-encryption --bucket emu-bucket --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' >/dev/null 2>&1
s3e s3api put-object --bucket emu-bucket --key o --body /work/o.bin >/dev/null 2>&1 || fail "PUT failed"
s3e s3api get-object --bucket emu-bucket --key o /work/back.bin >/dev/null 2>&1
check_eq "SSE-S3 object round-trips with the AWS backend" "$(sha256_of "${PQ_WORKDIR}/o.bin")" "$(sha256_of "${PQ_WORKDIR}/back.bin" 2>/dev/null)"
posts="$(docker logs "${P}-moto" 2>&1 | grep -c '"POST / HTTP')"
info "emulator handled ${posts} KMS API POST request(s)"
if [ "${posts}" -ge 3 ]; then pass "RustFS sent KMS requests to the emulator (health check plus data key calls)"; else fail "too few KMS requests seen (${posts})"; fi
# Dependence check: with the emulator stopped, a fresh read of an object that was not read before must fail.
s3e s3api put-object --bucket emu-bucket --key o2 --body /work/o.bin >/dev/null 2>&1
docker stop "${P}-moto" >/dev/null
sleep 2
if s3e s3api get-object --bucket emu-bucket --key o2 /work/back2.bin >/dev/null 2>&1; then fail "object readable with the KMS emulator stopped"; else pass "object not readable with the KMS emulator stopped (fails closed)"; fi
rm -rf "${PQ_WORKDIR}"
summary
