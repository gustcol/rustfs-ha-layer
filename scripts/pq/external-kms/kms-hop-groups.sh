#!/usr/bin/env bash
# Which TLS key exchange groups do the clients of the KMS hop offer? A local OpenSSL s_server
# with tracing plays the cloud endpoint inside a test network; the client under test is pointed
# at it (the endpoint setting of the OpenBao awskms seal, which from OpenBao 2.7 is the kms-aws
# plugin, and RUSTFS_KMS_AWS_ENDPOINT_URL for the RustFS aws backend) and trusts the test CA.
# The ClientHello shows what the client offers and which key share it sends. No cloud endpoint
# is contacted; the only outside request is the one-time pull of the plugin image from ghcr.io.
# Usage: kms-hop-groups.sh
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
xk_require_docker || exit 2
xk_init hop
NET="${XK_PROJECT}_default"
SS="${XK_PROJECT}-sserver"
trap 'docker rm -f "${SS}" >/dev/null 2>&1; docker network rm "${NET}" >/dev/null 2>&1; xk_cleanup' EXIT
xk_gen_ca "${XK_STATE}/certs/ca"
xk_gen_server "${XK_STATE}/certs/ca" "${XK_STATE}/certs/srv" sserver "DNS:sserver"
chmod 644 "${XK_STATE}/certs/srv/tls.key"
chmod 755 "${XK_STATE}/certs" "${XK_STATE}/certs/srv" "${XK_STATE}/certs/ca"
docker network create --subnet "$(grep XK_SUBNET "${XK_STATE}/compose.env" | cut -d= -f2)" "${NET}" >/dev/null
docker run -d --name "${SS}" --network "${NET}" --network-alias sserver --cpus 0.5 --memory 128m \
  -v "${XK_STATE}/certs/srv:/s:ro" --entrypoint openssl "${TOOLS_IMAGE}" \
  s_server -accept 4433 -cert /s/tls.crt -key /s/tls.key -trace -www >/dev/null

hello_groups() { # print the groups offered and the key shares sent in the last ClientHello
  docker logs "${SS}" 2>&1 | python3 -c '
import re, sys
t = sys.stdin.read()
hellos = t.split("ClientHello")[1:]
if not hellos:
    print("  no ClientHello seen"); sys.exit()
h = hellos[-1]
def block(name):
    m = re.search(r"extension_type=" + name + r".*?(?=extension_type=|\Z)", h, re.S)
    return m.group(0) if m else ""
groups = re.findall(r"(?m)^\s*(\w[\w-]*) \((\d+)\)\s*$", block("supported_groups"))
shares = re.findall(r"NamedGroup: (\w[\w-]*)", block("key_share")) or re.findall(r"(?m)^\s*(\w[\w-]*) \(\d+\)\s*$", block("key_share"))
print("  offered: " + " ".join(g for g, _ in groups))
print("  key shares sent: " + (" ".join(shares) if shares else "see raw trace"))
'
}

echo "== OpenBao ${OPENBAO_IMAGE##*/}, awskms seal (kms-aws plugin), Go TLS client"
cfg="${XK_STATE}/hop-bao.hcl"
cat >"${cfg}" <<'HCL'
disable_mlock = true
storage "raft" {
  path    = "/tmp/hop"
  node_id = "hop"
}
listener "tcp" {
  address     = "127.0.0.1:8200"
  tls_disable = true
}
api_addr     = "http://127.0.0.1:8200"
cluster_addr = "http://127.0.0.1:8201"
plugin_directory     = "/tmp/plugins"
plugin_auto_download = true
plugin "kms" "awskms" {
  image = "ghcr.io/openbao/openbao-plugin-kms-aws:v0.1.1@sha256:24a0a1294385a34224848d0d6ff2c9287f9c9b0ded1de953cc539dc76ced160c"
}
seal "awskms" {
  kms_key_id = "alias/hop"
  region     = "us-east-1"
  endpoint   = "https://sserver:4433"
}
HCL
chmod 644 "${cfg}"
docker run -d --name "${XK_PROJECT}-hopbao" --network "${NET}" --tmpfs /tmp/hop:uid=100 --tmpfs /tmp/plugins:uid=100,gid=1000,mode=750,exec --cpus 1 --memory 256m -v "${cfg}:/c.hcl:ro" \
  -v "${XK_STATE}/certs/srv:/trust:ro" -e SSL_CERT_FILE=/trust/ca.crt -e AWS_ACCESS_KEY_ID=hop -e AWS_SECRET_ACCESS_KEY=hop \
  -e AWS_EC2_METADATA_DISABLED=true --entrypoint bao "${OPENBAO_IMAGE}" server -config=/c.hcl >/dev/null
sleep 25
docker rm -f "${XK_PROJECT}-hopbao" >/dev/null 2>&1
hello_groups

echo "== RustFS 1.0.7, aws backend, rustls client"
docker rm -f "${SS}" >/dev/null 2>&1
docker run -d --name "${SS}" --network "${NET}" --network-alias sserver --cpus 0.5 --memory 128m \
  -v "${XK_STATE}/certs/srv:/s:ro" --entrypoint openssl "${TOOLS_IMAGE}" \
  s_server -accept 4433 -cert /s/tls.crt -key /s/tls.key -trace -www >/dev/null
sleep 2
docker run --rm --network "${NET}" --cpus 1 --memory 512m --security-opt "apparmor=${XK_APPARMOR_PROFILE:-rustfs-hardening-default}" \
  -v "${XK_STATE}/certs/srv:/trust:ro" -e SSL_CERT_FILE=/trust/ca.crt -e AWS_ACCESS_KEY_ID=hop -e AWS_SECRET_ACCESS_KEY=hop \
  -e AWS_EC2_METADATA_DISABLED=true -e RUSTFS_VOLUMES=/tmp/d -e RUSTFS_ACCESS_KEY=hopaccess -e RUSTFS_SECRET_KEY=hopsecret1234 \
  -e RUSTFS_KMS_ENABLE=true -e RUSTFS_KMS_BACKEND=aws -e RUSTFS_KMS_AWS_REGION=us-east-1 \
  -e RUSTFS_KMS_AWS_ENDPOINT_URL=https://sserver:4433 -e RUSTFS_KMS_DEFAULT_KEY_ID=alias/hop --tmpfs /tmp/d:uid=10001 \
  --entrypoint timeout "${RUSTFS_IMAGE}" 25 /etc/rustfs/entrypoint.sh rustfs >/dev/null 2>&1
hello_groups
