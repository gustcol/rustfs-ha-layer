#!/usr/bin/env bash
# OpenBao Transit for the encrypted runs. Sourced by paired.sh. Needs from the caller:
#   WORK_ROOT TOOLS_IMAGE CA_DIR SERVER_IDS KMS_PORT KMS_CPUS KMS_MEMS KMS_MEM_LIMIT KMS_NAME
#   BAO_IMAGE KMS_KEY HARNESS_DIR and the helpers in lib/common.sh, plus own_dir from paired.sh.
# Everything secret goes into mode 600 files below $KMS_DIR and is never printed.

KMS_DIR="${KMS_DIR:-$WORK_ROOT/kms}"
KMS_KEY="${KMS_KEY:-rustfs-sse}"

bao_exec() { # args... ; runs the bao CLI inside the container with the root token from the env
    docker exec -i -e BAO_ADDR="https://127.0.0.1:$KMS_PORT" -e BAO_CACERT=/tls/ca.pem -e BAO_TOKEN "$KMS_NAME" bao "$@"
}

kms_start() {
    local ids
    mkdir -p "$KMS_DIR/tls" "$KMS_DIR/data" "$KMS_DIR/config" "$KMS_DIR/server"
    chmod 700 "$KMS_DIR"
    # leaf certificate for the key server, signed by the same throwaway CA as the RustFS endpoints
    if [ ! -s "$KMS_DIR/tls/tls.crt" ]; then
        (
            cd "$KMS_DIR/tls" || exit 1
            openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout tls.key -out tls.csr \
                -subj "/CN=localhost" 2> /dev/null
            printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\n' > ext.cnf
            openssl x509 -req -in tls.csr -CA "$CA_DIR/ca.pem" -CAkey "$CA_DIR/ca.key" -CAcreateserial \
                -out tls.crt -days 30 -extfile ext.cnf 2> /dev/null
            cp "$CA_DIR/ca.pem" ca.pem
            rm -f tls.csr ext.cnf
        )
    fi
    ids=$(docker run --rm --network none --entrypoint id "$BAO_IMAGE" -u 2> /dev/null || echo 100):$(docker run --rm --network none --entrypoint id "$BAO_IMAGE" -g 2> /dev/null || echo 1000)
    own_dir_ids "$KMS_DIR/tls" 0700 "$ids"
    own_dir_ids "$KMS_DIR/data" 0700 "$ids"
    cat > "$KMS_DIR/config/openbao.hcl" <<HCL
ui            = false
disable_mlock = true
api_addr      = "https://127.0.0.1:$KMS_PORT"
cluster_addr  = "https://127.0.0.1:$((KMS_PORT + 1))"
storage "raft" {
  path    = "/openbao/file"
  node_id = "encperf-1"
}
listener "tcp" {
  address       = "127.0.0.1:$KMS_PORT"
  cluster_address = "127.0.0.1:$((KMS_PORT + 1))"
  tls_cert_file = "/tls/tls.crt"
  tls_key_file  = "/tls/tls.key"
  tls_min_version = "tls12"
  tls_key_exchange_preferences = ["X25519MLKEM768", "X25519", "CurveP256"]
}
HCL
    chmod 755 "$KMS_DIR/config"
    chmod 644 "$KMS_DIR/config/openbao.hcl"
    log "Starting OpenBao ($BAO_IMAGE) on cpus $KMS_CPUS"
    docker run -d --name "$KMS_NAME" --network host "${EXTRA_DOCKER_ARGS[@]+"${EXTRA_DOCKER_ARGS[@]}"}" \
        --cpuset-cpus "$KMS_CPUS" --cpuset-mems "$KMS_MEMS" --cpus "$(count_set "$KMS_CPUS")" \
        --memory "$KMS_MEM_LIMIT" --memory-swap "$KMS_MEM_LIMIT" --ulimit nofile=65536:65536 \
        -v "$KMS_DIR/config:/config:ro" -v "$KMS_DIR/tls:/tls:ro" -v "$KMS_DIR/data:/openbao/file" \
        "$BAO_IMAGE" server -config=/config/openbao.hcl > /dev/null
    STARTED+=("$KMS_NAME")
    local st
    for _ in $(seq 1 60); do
        st=$(docker exec -e BAO_ADDR="https://127.0.0.1:$KMS_PORT" -e BAO_CACERT=/tls/ca.pem "$KMS_NAME" bao status -format=json 2> /dev/null || true)
        [ -n "$st" ] && break
        sleep 1
    done
    [ -n "$st" ] || {
        docker logs --tail 20 "$KMS_NAME" >&2 || true
        die "OpenBao did not answer"
    }
    local init="$KMS_DIR/init.json"
    (
        umask 077
        docker exec -e BAO_ADDR="https://127.0.0.1:$KMS_PORT" -e BAO_CACERT=/tls/ca.pem "$KMS_NAME" \
            bao operator init -key-shares=1 -key-threshold=1 -format=json > "$init"
    )
    chmod 600 "$init"
    python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["unseal_keys_b64"][0], end="")' "$init" \
        | docker exec -i -e BAO_ADDR="https://127.0.0.1:$KMS_PORT" -e BAO_CACERT=/tls/ca.pem "$KMS_NAME" bao write sys/unseal key=- > /dev/null
    BAO_TOKEN=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["root_token"], end="")' "$init")
    export BAO_TOKEN
    for _ in $(seq 1 30); do
        bao_exec status > /dev/null 2>&1 && break
        sleep 1
    done
    bao_exec secrets enable transit > /dev/null
    bao_exec secrets enable -path=secret -version=2 kv > /dev/null
    bao_exec auth enable approle > /dev/null
    bao_exec write -f "transit/keys/$KMS_KEY" type=aes256-gcm96 > /dev/null
    sed "s/@KEY@/$KMS_KEY/g" "$HARNESS_DIR/tools/policies/rustfs-writer.hcl" | bao_exec policy write rustfs-writer - > /dev/null
    bao_exec write auth/approle/role/rustfs-writer token_policies=rustfs-writer token_ttl=12h token_max_ttl=24h secret_id_ttl=0 > /dev/null
    (
        umask 077
        bao_exec write -f -field=secret_id auth/approle/role/rustfs-writer/secret-id | tr -d '\n' > "$KMS_DIR/server/secret-id"
        printf 'RUSTFS_KMS_VAULT_APPROLE_ROLE_ID=%s\n' "$(bao_exec read -field=role_id auth/approle/role/rustfs-writer/role-id)" > "$KMS_DIR/server.env"
        # token for the Transit-alone benchmark (same policy as RustFS uses)
        bao_exec token create -policy=rustfs-writer -ttl=12h -field=token | tr -d '\n' > "$KMS_DIR/bench-token"
    )
    cp "$CA_DIR/ca.pem" "$KMS_DIR/server/ca.pem"
    chmod 600 "$KMS_DIR/server.env" "$KMS_DIR/server/secret-id" "$KMS_DIR/bench-token"
    chmod 644 "$KMS_DIR/server/ca.pem"
    own_dir_ids "$KMS_DIR/server" 0500 "$SERVER_IDS"
    unset BAO_TOKEN
    log "OpenBao ready, Transit key $KMS_KEY"
}
