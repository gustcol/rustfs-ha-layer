# OpenBao sealed by a PKCS#11 token (SoftHSM2 in this test). Sources: OpenBao docs,
# configuration/seal/pkcs11. The PIN comes from BAO_HSM_PIN, not from this file.
ui            = false
disable_mlock = true
api_addr      = "https://openbao:8200"
cluster_addr  = "https://openbao:8201"

storage "raft" {
  path    = "/openbao/file"
  node_id = "rustfs-enc-hsm-1"
}

listener "tcp" {
  address         = "0.0.0.0:8200"
  tls_cert_file   = "/certs/tls.crt"
  tls_key_file    = "/certs/tls.key"
  tls_min_version = "tls12"
  tls_key_exchange_preferences = ["X25519MLKEM768", "X25519", "CurveP256"]
}

seal "pkcs11" {
  lib         = "/usr/lib/softhsm/libsofthsm2.so"
  token_label = "bao-seal"
  key_label   = "bao-root-key-aes"
  mechanism   = "AES_GCM"
}
