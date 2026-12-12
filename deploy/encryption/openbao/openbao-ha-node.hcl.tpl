# OpenBao node of the HA KMS profile: integrated raft storage, three nodes, Transit auto-unseal
# from a separate instance (openbao-seal). @NODE@ is replaced by the container entrypoint.
# Sources: OpenBao docs configuration/storage/raft (retry_join), configuration/seal/transit.
ui            = false
# 2.7 has no mlock setting to disable (the 2.6 field "disable_mlock" is now unknown).
api_addr      = "https://@NODE@:8200"
cluster_addr  = "https://@NODE@:8201"

storage "raft" {
  path    = "/openbao/file"
  node_id = "@NODE@"
  retry_join {
    leader_api_addr     = "https://openbao1:8200"
    leader_ca_cert_file = "/certs/ca.crt"
  }
  retry_join {
    leader_api_addr     = "https://openbao2:8200"
    leader_ca_cert_file = "/certs/ca.crt"
  }
  retry_join {
    leader_api_addr     = "https://openbao3:8200"
    leader_ca_cert_file = "/certs/ca.crt"
  }
}

listener "tcp" {
  address         = "0.0.0.0:8200"
  tls_cert_file   = "/certs/tls.crt"
  tls_key_file    = "/certs/tls.key"
  tls_min_version = "tls13"
  # Hybrid only: the clients of this listener (RustFS, the bao CLI, other OpenBao nodes, the
  # HAProxy health check) are all Go or OpenSSL 3.5 programs that offer X25519MLKEM768.
  tls_key_exchange_preferences = ["X25519MLKEM768"]
}

# The seal "transit" stanza (address, key, CA and the token) is generated at start into
# /tmp/seal.hcl by the container command, so the token is never in this file.
