# Base OpenBao server configuration for the external KMS profiles. A provider overlay adds the
# seal stanza as a second file in the same directory.
ui            = false
disable_mlock = true
api_addr      = "https://openbao:8200"
cluster_addr  = "https://openbao:8201"

storage "raft" {
  path    = "/openbao/file"
  node_id = "extkms-1"
}

listener "tcp" {
  address         = "0.0.0.0:8200"
  tls_cert_file   = "/certs/tls.crt"
  tls_key_file    = "/certs/tls.key"
  tls_min_version = "tls12"
}

# Audit log to the container's stdout, so a test can see which Transit paths were called.
# OpenBao 2.6 refuses "bao audit enable" over the API and wants the device in the config.
# Request and response bodies are HMAC-salted by default; no secret value is logged in clear.
audit "file" "stdout" {
  options {
    file_path = "stdout"
  }
}
