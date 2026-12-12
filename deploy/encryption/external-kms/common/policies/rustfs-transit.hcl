# Least-privilege policy for the RustFS identity on a Transit mount that RustFS does not own.
# @KEY@ is replaced with the Transit key name by the scripts.
#
# What the 1.0.7 vault-transit backend calls (crates/kms/src/backends/vault_transit.rs):
#   PUT  : read transit/keys/<key> and the KV v2 metadata record (key state, cached), then
#          update transit/encrypt/<key>. RustFS makes the data key itself, so the Transit
#          "datakey" endpoint is never called and is not granted here.
#   GET  : update transit/decrypt/<key>.
#   boot : list transit/keys (health check, key names only).
# Nothing here can create, rotate, export, delete or reconfigure a key.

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

path "transit/keys" {
  capabilities = ["list"]
}
