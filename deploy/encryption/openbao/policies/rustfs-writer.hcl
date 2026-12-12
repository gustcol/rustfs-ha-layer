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

# "create" is used once: on first use of a key RustFS writes a create-only (check-and-set 0)
# metadata record when none exists (get_key_metadata in vault_transit.rs). "read" is every later
# use. "update" is not granted: it is only needed to change key state through the RustFS admin
# API (enable, disable, schedule deletion), which this layer leaves to the operator in OpenBao.
path "secret/data/rustfs/kms/transit-metadata/@KEY@" {
  capabilities = ["create", "read"]
}

path "secret/metadata/rustfs/kms/transit-metadata/@KEY@" {
  capabilities = ["read"]
}

# Startup health check: RustFS lists the Transit mount (key names only, no key material).
# Without this the server refuses to start with a 403 from the Transit health check.
path "transit/keys" {
  capabilities = ["list"]
}
