# Identity for RustFS on a server it does not own. Same content as
# ../common/policies/rustfs-transit.hcl, kept here so the profile is self-contained.
# @KEY@ is the Transit key name. For a namespaced server the paths are relative to the namespace.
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
