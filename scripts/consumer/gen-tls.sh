#!/usr/bin/env bash
# Private CA and server certificates for the TLS variant.
#
#   gen-tls.sh init   <dir> [days]      create the CA and the leaves for every service name below
#   gen-tls.sh rotate <dir> <name> [days]   issue a new leaf for one name with the same CA, replacing the files atomically
#
# Layout under <dir> (the directory is what the TLS override mounts, read-only):
#   ca/ca.crt            public CA certificate: give it to the application and to rclone
#   ca/ca.key            CA key, mode 0600, root only; keep it off the server when you can
#   single/ node0/ ... node3/   rustfs_cert.pem, rustfs_key.pem (mode 0600, uid 10001), ca.crt
#   haproxy/             haproxy.pem (certificate chain plus key, mode 0600, uid 99), ca.crt
# Leaves are ECDSA P-256 with SANs: the service name, "rustfs" (the name the application uses), localhost, 127.0.0.1.
# Needs only openssl. Values are never printed.
set -euo pipefail

names=(single node0 node1 node2 node3 haproxy)

owner_for() { if [ "$1" = haproxy ]; then echo 99:99; else echo 10001:10001; fi; }

issue() { # issue <dir> <name> <days>
    local dir=$1 name=$2 days=$3 d tmp san
    d=$dir/$name
    tmp=$(mktemp -d)
    mkdir -p "$d"
    san="DNS:$name,DNS:rustfs,DNS:localhost,IP:127.0.0.1"
    openssl ecparam -name prime256v1 -genkey -noout -out "$tmp/key.pem" 2> /dev/null
    openssl req -new -key "$tmp/key.pem" -subj "/CN=$name" -out "$tmp/req.csr"
    printf 'subjectAltName=%s\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth,clientAuth\n' "$san" > "$tmp/ext"
    openssl x509 -req -in "$tmp/req.csr" -CA "$dir/ca/ca.crt" -CAkey "$dir/ca/ca.key" -CAcreateserial -CAserial "$tmp/serial" \
        -days "$days" -sha256 -extfile "$tmp/ext" -out "$tmp/cert.pem" 2> /dev/null
    umask 077
    if [ "$name" = haproxy ]; then
        cat "$tmp/cert.pem" "$tmp/key.pem" > "$d/.haproxy.pem.new"
        chown "$(owner_for "$name")" "$d/.haproxy.pem.new" 2> /dev/null || true
        mv -f "$d/.haproxy.pem.new" "$d/haproxy.pem"
    else
        cp "$tmp/key.pem" "$d/.key.new"
        cp "$tmp/cert.pem" "$d/.cert.new"
        chown "$(owner_for "$name")" "$d/.key.new" "$d/.cert.new" 2> /dev/null || true
        mv -f "$d/.key.new" "$d/rustfs_key.pem"
        mv -f "$d/.cert.new" "$d/rustfs_cert.pem"
    fi
    cp "$dir/ca/ca.crt" "$d/ca.crt"
    chmod 644 "$d/ca.crt"
    chmod 755 "$d"
    rm -rf "$tmp"
}

cmd=${1:-}
dir=${2:-}
case "$cmd" in
    init)
        [ -n "$dir" ] || { echo "usage: gen-tls.sh init <dir> [days]" >&2; exit 2; }
        days=${3:-825}
        [ ! -e "$dir/ca/ca.crt" ] || { echo "refusing to overwrite the CA in $dir" >&2; exit 1; }
        umask 077
        mkdir -p "$dir/ca"
        openssl ecparam -name prime256v1 -genkey -noout -out "$dir/ca/ca.key" 2> /dev/null
        openssl req -new -x509 -key "$dir/ca/ca.key" -sha256 -days "$days" -subj "/CN=consumer-private-ca" \
            -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" -out "$dir/ca/ca.crt"
        chmod 644 "$dir/ca/ca.crt"
        chmod 755 "$dir"
        for n in "${names[@]}"; do issue "$dir" "$n" "$days"; done
        echo "wrote CA and ${#names[@]} leaf certificates in $dir"
        ;;
    rotate)
        name=${3:?usage: gen-tls.sh rotate <dir> <name> [days]}
        issue "$dir" "$name" "${4:-825}"
        echo "rotated the leaf for $name"
        ;;
    *)
        sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
        exit 2
        ;;
esac
