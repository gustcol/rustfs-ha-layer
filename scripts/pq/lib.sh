#!/usr/bin/env bash
# Shared helpers for the verification scripts. Source this file, do not run it.
# shellcheck disable=SC2034  # variables are used by the scripts that source this file

PQ_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENC_DIR="$(cd "${PQ_LIB_DIR}/../../deploy/encryption" && pwd)"

# Tools image: OpenSSL 3.5 (ML-KEM capable client and s_server), curl built on
# OpenSSL 3.5, tcpdump and tshark. Pinned by digest.
TOOLS_IMAGE="${TOOLS_IMAGE:-nicolaka/netshoot@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a}"
AWSCLI_IMAGE="${AWSCLI_IMAGE:-amazon/aws-cli:2.43.7@sha256:7c55c4b0a46756763006bc78766dcbcbb30f1642f26a5ec73b31af255bff12bd}"

PQ_PASS=0
PQ_FAIL=0

pass() { echo "PASS: $*"; PQ_PASS=$((PQ_PASS + 1)); }
fail() { echo "FAIL: $*"; PQ_FAIL=$((PQ_FAIL + 1)); }
info() { echo "      $*"; }

# check <description> <expected> <actual>: PASS when equal.
check_eq() {
  if [ "$2" = "$3" ]; then pass "$1 (got: $3)"; else fail "$1 (expected: $2, got: $3)"; fi
}

summary() {
  echo "----"
  echo "passed: ${PQ_PASS}  failed: ${PQ_FAIL}"
  [ "${PQ_FAIL}" -eq 0 ]
}

# Load the stack configuration written by stack.sh (.env). Credentials stay in
# files and are never echoed.
load_env() {
  if [ -f "${ENC_DIR}/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    . "${ENC_DIR}/.env"
    set +a
  fi
  ENC_TOPOLOGY="${ENC_TOPOLOGY:-}"
  if [ -z "${ENC_TOPOLOGY}" ] && [ -f "${ENC_DIR}/.stack-state" ]; then ENC_TOPOLOGY="$(cat "${ENC_DIR}/.stack-state")"; fi
  case "${ENC_TOPOLOGY}" in
    readonly) ENC_PROJECT="${ENC_PROJECT_BASE:-rustfsha-enc}-ro" ;;
    distributed) ENC_PROJECT="${ENC_PROJECT_BASE:-rustfsha-enc}-dist" ;;
    *) echo "set ENC_TOPOLOGY=readonly|distributed (or run stack.sh up first)" >&2; return 1 ;;
  esac
  ENC_NET="${ENC_PROJECT}_edge"
  ENC_NET_KMS="${ENC_PROJECT}_kms"
  ENC_WRITE_HOST=writer
  [ "${ENC_TOPOLOGY}" = readonly ] || ENC_WRITE_HOST=node0
  ENC_SCHEME="${ENC_SCHEME:-https}"
}

# tool <docker run args...> -- <command...>: run in the tools image on the stack network.
tools() {
  docker run --rm --network "${ENC_TOOLS_NET:-${ENC_NET}}" -v "${ENC_DIR}/certs:/certs:ro" "${TOOLS_IMAGE}" "$@"
}

# s_client_probe <host> <port> <extra s_client args...>: run one handshake and print the raw
# output (stdout and stderr).
s_client_probe() {
  local host="$1" port="$2"
  shift 2
  tools sh -c "echo | openssl s_client -connect ${host}:${port} -servername ${host} -CAfile /certs/ca/ca.crt $* 2>&1" || true
}

# negotiated_group <host> <port> <groups> [extra s_client args]: the key exchange group the
# server selected, or NONE when the handshake did not complete.
negotiated_group() {
  local host="$1" port="$2" groups="$3"
  shift 3
  local out g
  out="$(s_client_probe "${host}" "${port}" -groups "'${groups}'" "$@")"
  if grep -Eq 'Cipher is \(NONE\)|Cipher *: 0000' <<<"${out}" || ! grep -q 'Verification: OK' <<<"${out}"; then
    echo NONE
    return
  fi
  g="$(sed -n 's/.*Negotiated TLS1.3 group: *//p' <<<"${out}" | head -1)"
  if [ -z "${g}" ]; then
    g="$(sed -n 's/.*Peer Temp Key: *//p' <<<"${out}" | head -1)"
    case "${g}" in
      ECDH,*) g="$(cut -d, -f2 <<<"${g}" | tr -d ' ')" ;;
      *) g="$(cut -d, -f1 <<<"${g}")" ;;
    esac
    [ "${g}" != prime256v1 ] || g=secp256r1
  fi
  echo "${g:-NONE}"
}

# tls_version <host> <port> [extra s_client args]: negotiated protocol, or NONE.
tls_version() {
  local host="$1" port="$2"
  shift 2
  local out
  out="$(s_client_probe "${host}" "${port}" "$@")"
  if grep -Eq 'Cipher is \(NONE\)|Cipher *: 0000' <<<"${out}" || ! grep -q 'Verification: OK' <<<"${out}"; then
    echo NONE
    return
  fi
  sed -n 's/^ *Protocol *: *//p' <<<"${out}" | head -1
}

# ip_map: "ip=name" pairs for the containers on every network of this project (edge, kms, and with
# ENC_OBS=1 otlp and mon, where the nodes talk to each other too), for awk. The network list comes
# from the compose project label, not from a fixed list.
ip_map() {
  local nets=()
  mapfile -t nets < <(docker network ls --filter "label=com.docker.compose.project=${ENC_PROJECT}" --format '{{.Name}}')
  [ "${#nets[@]}" -gt 0 ] || nets=("${ENC_NET}" "${ENC_NET_KMS:-${ENC_NET}}")
  docker network inspect "${nets[@]}" --format '{{range .Containers}}{{.IPv4Address}} {{.Name}}{{"\n"}}{{end}}' \
    | awk 'NF==2 {split($1,a,"/"); printf "%s=%s ", a[1], $2}'
}

# capture_start <capture-name> <container> <port> <seconds>: tcpdump inside the container's
# network namespace, then tshark prints one line per ClientHello/ServerHello:
#   src dst type(1=client,2=server) offered_groups selected_key_share_group
# Read the result with capture_result after the capture time has passed.
capture_start() {
  local name="$1" container="$2" port="$3" secs="$4"
  docker rm -f "${name}" >/dev/null 2>&1 || true
  docker run -d --name "${name}" --net "container:${container}" --cap-add NET_RAW --cap-add NET_ADMIN "${TOOLS_IMAGE}" sh -c "
    timeout ${secs} tcpdump -i any -w /tmp/c.pcap -s 0 'tcp port ${port}' >/dev/null 2>&1
    tshark -r /tmp/c.pcap -Y 'tls.handshake.type==1 || tls.handshake.type==2' -T fields \
      -e ip.src -e ip.dst -e tls.handshake.type -e tls.handshake.extensions_supported_group \
      -e tls.handshake.extensions_key_share_group -e tcp.stream 2>/dev/null" >/dev/null
  sleep 2
}

capture_result() {
  local name="$1"
  docker wait "${name}" >/dev/null
  docker logs "${name}" 2>&1 | awk -F'\t' -v OFS='\t' -v map="$(ip_map)" '
    BEGIN { n = split(map, kv, " "); for (i = 1; i <= n; i++) { split(kv[i], p, "="); name[p[1]] = p[2] } }
    { if ($1 in name) $1 = name[$1]; if ($2 in name) $2 = name[$2]; print }'
  docker rm -f "${name}" >/dev/null 2>&1 || true
}

# hello_summary: read capture_result output on stdin, keep the last ServerHello of every TCP
# stream (a HelloRetryRequest would be an earlier one) and print
#   "<client> -> <server> <group name>" once per stream.
# Group code points: 4588 = 0x11ec X25519MLKEM768, 29 = X25519, 23 = secp256r1.
hello_summary() {
  awk -F'\t' '$3 == 2 { last[$6] = $1 "\t" $2 "\t" $5 }
    END { for (s in last) { split(last[s], f, "\t");
      g = f[3]; if (g == 4588) g = "X25519MLKEM768"; else if (g == 29) g = "X25519"; else if (g == 23) g = "secp256r1";
      print f[2] " -> " f[1] " " g } }' | sort
}

sha256_of() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }

# bao_exec <token> <bao args...>: run the bao CLI inside the stack's OpenBao container.
bao_exec() {
  local token="$1"
  shift
  # The token goes through the environment of the docker client, not through argv.
  BAO_TOKEN="${token}" docker exec -e BAO_TOKEN "${BAO_EXEC_CONTAINER:-${ENC_PROJECT}-openbao}" bao "$@"
}

# s3 <host[:port]> <aws args...>: run the AWS CLI against host (default port 9000) on the stack
# network with the root credentials read from the secrets files (never placed in the command
# line). Files under PQ_WORKDIR are visible as /work.
s3() {
  local host="$1"
  shift
  case "${host}" in *:*) ;; *) host="${host}:9000" ;; esac
  local scheme="${ENC_SCHEME:-https}" cfg rc
  cfg="$(mktemp)"
  printf '[default]\nregion = us-east-1\ns3 =\n  addressing_style = path\n  multipart_threshold = %s\n  multipart_chunksize = %s\n' \
    "${PQ_MULTIPART_THRESHOLD:-64MB}" "${PQ_MULTIPART_CHUNK:-8MB}" >"${cfg}"
  docker run --rm --network "${ENC_NET}" \
    -v "${ENC_DIR}/secrets/${PQ_CRED_DIR:-root}:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" -v "${cfg}:/aws-config:ro" \
    -v "${PQ_WORKDIR:-${PWD}}:/work" -w /work \
    -e AWS_CONFIG_FILE=/aws-config -e AWS_CA_BUNDLE=/ca/ca.crt -e AWS_EC2_METADATA_DISABLED=true \
    --entrypoint sh "${AWSCLI_IMAGE}" -c \
    'AK="$(cat "/run/secrets/$1")"; SK="$(cat "/run/secrets/$2")"; ep="$3"; shift 3; AWS_ACCESS_KEY_ID="$AK" AWS_SECRET_ACCESS_KEY="$SK" exec aws --endpoint-url "$ep" "$@"' \
    sh "${PQ_CRED_AK:-root-access-key}" "${PQ_CRED_SK:-root-secret-key}" "${scheme}://${host}" "$@"
  rc=$?
  rm -f "${cfg}"
  return ${rc}
}

# adminapi <host[:port]> <METHOD> <path-and-query> [curl args]: SigV4-signed request to the
# RustFS admin API (service name s3, region us-east-1) with the root credentials. A request body
# is read from stdin when curl is given --data-binary @-.
adminapi() {
  local host="$1" method="$2" path="$3"
  shift 3
  case "${host}" in *:*) ;; *) host="${host}:9000" ;; esac
  # The request body (if any) is passed by the caller as --data-binary @- on stdin; the
  # credentials are written to a curl config file inside the container with the shell builtin
  # printf, so they are in no process argument list.
  docker run --rm -i --network "${ENC_NET}" -v "${ENC_DIR}/secrets/root:/run/secrets:ro" -v "${ENC_DIR}/certs/ca:/ca:ro" \
    "${TOOLS_IMAGE}" sh -c \
    'm=$1; u=$2; shift 2; umask 077; printf "user = \"%s:%s\"\n" "$(cat /run/secrets/root-access-key)" "$(cat /run/secrets/root-secret-key)" >/tmp/c.cfg; curl -sS -w "\nHTTP %{http_code}\n" --cacert /ca/ca.crt --aws-sigv4 "aws:amz:us-east-1:s3" -K /tmp/c.cfg -X "$m" "$u" "$@"' \
    sh "${method}" "${ENC_SCHEME:-https}://${host}${path}" "$@"
}

# s3r <host[:port]> <aws args...>: like s3, but with the read-only IAM user (./stack.sh reader-user).
# Clients that only read use this; the replicas do not know the writer's root credential.
s3r() { PQ_CRED_DIR=reader PQ_CRED_AK=access-key PQ_CRED_SK=secret-key s3 "$@"; }
