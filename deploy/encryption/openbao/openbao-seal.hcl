# Separate OpenBao that only holds the Transit key used to auto-unseal the KMS cluster nodes.
# Shamir-sealed: after a restart of this instance it needs a manual unseal; running nodes stay
# unsealed, and a node that restarts while it is sealed cannot unseal itself.
# OpenBao server for the encrypted RustFS test stacks (TLS listener, raft storage).
# Sources: OpenBao docs, configuration/listener/tcp (tls_key_exchange_preferences),
# configuration/storage/raft, and docs/operations/kms-openbao-compatibility.md in this repo
# (OpenBao has no "file" storage; raft is used even for one node).
ui            = false
# 2.7 has no mlock setting to disable (the 2.6 field "disable_mlock" is now unknown).
api_addr      = "https://openbao-seal:8200"
cluster_addr  = "https://openbao-seal:8201"

storage "raft" {
  path    = "/openbao/file"
  node_id = "rustfs-enc-seal"
}

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_cert_file = "/certs/tls.crt"
  tls_key_file  = "/certs/tls.key"
  tls_min_version = "tls13"
  # Hybrid group first, classical fallback. Go has supported X25519MLKEM768 since 1.24;
  # listing it here makes the intent explicit and survives a changed default.
  # Hybrid only: the clients of this listener (RustFS, the bao CLI, other OpenBao nodes, the
  # HAProxy health check) are all Go or OpenSSL 3.5 programs that offer X25519MLKEM768.
  tls_key_exchange_preferences = ["X25519MLKEM768"]
}
