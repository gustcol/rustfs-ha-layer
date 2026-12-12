# Identity for RustFS nodes that write encrypted objects (the writer, or every node of a
# distributed cluster). Replace @KEY@ with the Transit key name (stack.sh does this).
#
# RustFS's vault-transit backend generates the data key itself and has Transit encrypt it, so
# the write path needs "encrypt", not "datakey". It also reads the Transit key (state gate) and
# a KV v2 metadata record for the key (default mount "secret", prefix
# "rustfs/kms/transit-metadata", see crates/kms/src/backends/vault_transit.rs).
# No key create, rotate, export, delete or list rights: key lifecycle stays with the operator.

path "transit/encrypt/@KEY@" {
  capabilities = ["update"]
}

path "transit/decrypt/@KEY@" {
  capabilities = ["update"]
}

path "transit/keys/@KEY@" {
  capabilities = ["read"]
}

path "secret/data/rustfs/kms/transit-metadata/@KEY@" {
  capabilities = ["create", "read", "update"]
}

path "secret/metadata/rustfs/kms/transit-metadata/@KEY@" {
  capabilities = ["read"]
}

# Startup health check: RustFS lists the Transit mount (key names only, no key material).
# Without this the server refuses to start with a 403 from the Transit health check.
path "transit/keys" {
  capabilities = ["list"]
}
