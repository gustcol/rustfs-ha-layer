# Identity for a RustFS node that writes encrypted objects (from the encryption layer, same rules).
# RustFS generates the data key itself and has Transit encrypt it, so "encrypt" is needed, not
# "datakey". It also reads the key and a KV v2 metadata record, and lists the Transit mount at start.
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
