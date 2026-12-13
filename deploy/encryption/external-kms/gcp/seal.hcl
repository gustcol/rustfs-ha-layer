# OpenBao seal stanza for Google Cloud KMS. Provider specific values come from the environment:
#   GOOGLE_APPLICATION_CREDENTIALS   path of a mounted service account key file (mode 600), or
#                                    leave unset on GCE/GKE and use the attached identity
#   GOOGLE_PROJECT, GOOGLE_REGION    project and location of the key ring
#   VAULT_GCPCKMS_SEAL_KEY_RING, VAULT_GCPCKMS_SEAL_CRYPTO_KEY
# Needs a symmetric ENCRYPT_DECRYPT key; the seal calls Encrypt and Decrypt on the crypto key.
# From OpenBao 2.7 this seal is the external kms-gcp plugin, pulled from its OCI image (pinned by
# digest) at the first start; see common/docker-compose.plugins.yml and docs/EXTERNAL-KMS.md.
plugin "kms" "gcpckms" {
  image = "ghcr.io/openbao/openbao-plugin-kms-gcp:v0.1.1@sha256:8cdd065e849c9e2efa95806292d130b332976761e253a42723289ca6f9be3790"
}

seal "gcpckms" {
}
