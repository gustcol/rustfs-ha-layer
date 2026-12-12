# OpenBao 2.7 or later sealed by a PKCS#11 token (SoftHSM2 in this test). From 2.7 the pkcs11
# seal is not built in: it is the external kms-pkcs11 plugin, declared below and pulled once
# from its OCI image (pinned by digest) into plugin_directory. Sources: OpenBao docs,
# configuration/seal/pkcs11, guides/unseal/pkcs11/generic, 2.7.0 release notes.
# The PIN comes from BAO_HSM_PIN, not from this file.
ui            = false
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

plugin_directory     = "/openbao/plugins"
plugin_auto_download = true

plugin "kms" "pkcs11" {
  image = "ghcr.io/openbao/openbao-plugin-kms-pkcs11:v0.2.1@sha256:babba58243c7db7ffb9b906e25f35643704e8814792f5b678b3c215acba284f5"
}

seal "pkcs11" {
  lib         = "/usr/lib/softhsm/libsofthsm2.so"
  token_label = "bao-seal"
  key_label   = "bao-root-key-aes"
  mechanism   = "AES_GCM"
}
