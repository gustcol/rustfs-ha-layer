#!/usr/bin/env bash
# Which common S3 clients work against the edge in each TLS mode, and what do they offer?
# Each client runs in its official image on the stack network, with a fixed address, and does one
# bucket listing against https://haproxy:8443 with the read-only IAM user. tcpdump in the HAProxy
# network namespace captures the ClientHello of every client; tshark prints the supported groups
# it offered. In strict mode only clients that offer X25519MLKEM768 can connect.
# Clients: AWS CLI v2 (the pinned one and the current one), rclone, AWS SDK for JavaScript v3 on
# Node, curl (two builds), Python boto3. The TLS library and version of each is recorded.
# Output: a table plus PASS/FAIL lines for the expectations that follow from the mode:
#   classical, hybrid: every client must work (hybrid mode must serve clients that do not offer the hybrid group)
#   strict: a client works if and only if it offered X25519MLKEM768
# Usage: ENC_TOPOLOGY=readonly|distributed client-matrix.sh [modes...]   (default: hybrid strict)
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
P="${ENC_PROJECT}"
MODES=("$@")
[ ${#MODES[@]} -gt 0 ] || MODES=(hybrid strict)
BASEIP="$(docker network inspect "${ENC_NET}" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' | sed 's|\.0/24||')"
READER="${ENC_DIR}/secrets/reader"
START_MODE="${ENC_TLS_MODE:-hybrid}"

# name|image|command (runs in sh; $AK/$SK hold the credentials; the CA is /ca/ca.crt)
CLIENTS=(
  "aws-cli-old|amazon/aws-cli:2.34.0|AWS_CA_BUNDLE=/ca/ca.crt aws --endpoint-url https://haproxy:8443 s3api list-buckets --query 'Buckets[0].Name' --output text"
  "aws-cli-pinned|${AWSCLI_IMAGE}|AWS_CA_BUNDLE=/ca/ca.crt aws --endpoint-url https://haproxy:8443 s3api list-buckets --query 'Buckets[0].Name' --output text"
  "rclone|rclone/rclone:latest|rclone lsd :s3: --s3-provider Other --s3-endpoint https://haproxy:8443 --s3-access-key-id \$AK --s3-secret-access-key \$SK --ca-cert /ca/ca.crt"
  "node-sdk-v3|node:lts-alpine|cd /tmp && npm init -y >/dev/null 2>&1 && npm install --silent @aws-sdk/client-s3 >/dev/null 2>&1 && NODE_EXTRA_CA_CERTS=/ca/ca.crt node -e \"const {S3Client,ListBucketsCommand}=require('@aws-sdk/client-s3');new S3Client({region:'us-east-1',endpoint:'https://haproxy:8443',forcePathStyle:true,credentials:{accessKeyId:process.env.AK,secretAccessKey:process.env.SK}}).send(new ListBucketsCommand({})).then(r=>console.log('ok',r.Buckets.length)).catch(e=>{console.error(e.message);process.exit(1)})\""
  "boto3|python:3-slim|pip install -q boto3 >/dev/null 2>&1 && python -c \"import boto3,os;c=boto3.client('s3',endpoint_url='https://haproxy:8443',aws_access_key_id=os.environ['AK'],aws_secret_access_key=os.environ['SK'],region_name='us-east-1',verify='/ca/ca.crt');print('ok',len(c.list_buckets()['Buckets']))\""
  "curl-openssl3.5|${TOOLS_IMAGE}|curl -sS -f -o /dev/null --cacert /ca/ca.crt --aws-sigv4 aws:amz:us-east-1:s3 --user \$AK:\$SK https://haproxy:8443/"
  "curl-alpine|curlimages/curl:latest|curl -sS -f -o /dev/null --cacert /ca/ca.crt --aws-sigv4 aws:amz:us-east-1:s3 --user \$AK:\$SK https://haproxy:8443/"
)
# TLS library and version per client (best effort, printed once)
VERSION_CMDS=(
  "aws-cli-old|aws --version"
  "aws-cli-pinned|aws --version"
  "rclone|rclone version | head -4"
  "node-sdk-v3|node -p \"'node '+process.version+' openssl '+process.versions.openssl\""
  "boto3|python -c 'import ssl,sys;print(sys.version.split()[0], ssl.OPENSSL_VERSION)'"
  "curl-openssl3.5|curl -V | head -1"
  "curl-alpine|curl -V | head -1"
)

run_client() { # run_client <index> <name> <image> <cmd> -> exit status, writes output to ${WORK}/<name>.out
  local idx="$1" name="$2" image="$3" cmd="$4"
  docker run --rm --user 0:0 --name "${P}-cm-${name}" --network "${ENC_NET}" --ip "${BASEIP}.$((100 + idx))" \
    -v "${READER}:/run/reader:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" --entrypoint sh "${image}" \
    -c 'AK="$(cat /run/reader/access-key)"; SK="$(cat /run/reader/secret-key)"; export AK SK AWS_ACCESS_KEY_ID="$AK" AWS_SECRET_ACCESS_KEY="$SK" AWS_DEFAULT_REGION=us-east-1; '"${cmd}" \
    >"${WORK}/${name}.out" 2>&1
}

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"; docker rm -f "${P}-cm-cap" >/dev/null 2>&1' EXIT
for img in "${AWSCLI_IMAGE}" amazon/aws-cli:2.34.0 rclone/rclone:latest node:lts-alpine python:3-slim curlimages/curl:latest; do docker pull -q "${img}" >/dev/null 2>&1; done

echo "== TLS library and version of each client"
for v in "${VERSION_CMDS[@]}"; do
  name="${v%%|*}"; vcmd="${v#*|}"
  image=""; for c in "${CLIENTS[@]}"; do [ "${c%%|*}" = "${name}" ] && { rest="${c#*|}"; image="${rest%%|*}"; }; done
  out="$(docker run --rm --entrypoint sh "${image}" -c "${vcmd}" 2>&1 | head -6 | tr '\n' ';')"
  echo "  ${name} (${image%%@*}): ${out}"
done

declare -A RESULT OFFERED
for mode in "${MODES[@]}"; do
  echo "== mode ${mode}"
  ( cd "${ENC_DIR}" && ./stack.sh mode "${ENC_TOPOLOGY}" "${mode}" >/dev/null 2>&1 )
  sleep 4
  docker rm -f "${P}-cm-cap" >/dev/null 2>&1
  docker run -d --name "${P}-cm-cap" --net "container:${P}-haproxy" --cap-add NET_RAW --cap-add NET_ADMIN "${TOOLS_IMAGE}" sh -c "
    tcpdump -U -i any -w /tmp/c.pcap -s 0 'tcp port 8443' >/dev/null 2>&1 &
    TP=\$!
    while [ ! -f /tmp/stop ]; do sleep 1; done
    kill -INT \$TP; wait \$TP
    tshark -r /tmp/c.pcap -d tcp.port==8443,tls -Y 'tls.handshake.type==1' -T fields -e ip.src -e tls.handshake.extensions_supported_group 2>/dev/null" >/dev/null
  sleep 2
  i=0
  for c in "${CLIENTS[@]}"; do
    i=$((i + 1))
    name="${c%%|*}"; rest="${c#*|}"; image="${rest%%|*}"; cmd="${rest#*|}"
    if run_client "${i}" "${name}" "${image}" "${cmd}"; then RESULT["${mode}/${name}"]=works; else RESULT["${mode}/${name}"]=REFUSED; fi
  done
  sleep 2
  docker exec "${P}-cm-cap" touch /tmp/stop
  docker wait "${P}-cm-cap" >/dev/null
  caps="$(docker logs "${P}-cm-cap" 2>/dev/null)"
  docker rm -f "${P}-cm-cap" >/dev/null 2>&1
  i=0
  for c in "${CLIENTS[@]}"; do
    i=$((i + 1)); name="${c%%|*}"
    groups="$(awk -v ip="${BASEIP}.$((100 + i))" '$1 == ip { print $2; exit }' <<<"${caps}")"
    case ",${groups}," in *,0x11ec,*) OFFERED["${name}"]=yes ;; *) OFFERED["${name}"]=no ;; esac
    [ -n "${groups}" ] || OFFERED["${name}"]="no ClientHello seen"
  done
  printf '  %-18s %-10s %s\n' client result "offers X25519MLKEM768"
  for c in "${CLIENTS[@]}"; do
    name="${c%%|*}"
    printf '  %-18s %-10s %s\n' "${name}" "${RESULT[${mode}/${name}]}" "${OFFERED[${name}]}"
    case "${mode}" in
      strict)
        if [ "${OFFERED[${name}]}" = yes ]; then want=works; else want=REFUSED; fi
        check_eq "strict: ${name} (offers hybrid: ${OFFERED[${name}]})" "${want}" "${RESULT[${mode}/${name}]}"
        ;;
      *) check_eq "${mode}: ${name} works" works "${RESULT[${mode}/${name}]}" ;;
    esac
  done
done
( cd "${ENC_DIR}" && ./stack.sh mode "${ENC_TOPOLOGY}" "${START_MODE}" >/dev/null 2>&1 )
summary
