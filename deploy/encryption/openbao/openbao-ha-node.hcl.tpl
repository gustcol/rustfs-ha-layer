# OpenBao node of the HA KMS profile: integrated raft storage, three nodes, Transit auto-unseal
# from a separate instance (openbao-seal). @NODE@ is replaced by the container entrypoint.
# Sources: OpenBao docs configuration/storage/raft (retry_join), configuration/seal/transit.
# The seal token comes from BAO_TOKEN in the environment, not from this file.
ui            = false
disable_mlock = true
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
  tls_min_version = "tls12"
  tls_key_exchange_preferences = ["X25519MLKEM768", "X25519", "CurveP256"]
}

seal "transit" {
  address     = "https://openbao-seal:8200"
  key_name    = "autounseal"
  mount_path  = "transit/"
  tls_ca_cert = "/certs/ca.crt"
}
