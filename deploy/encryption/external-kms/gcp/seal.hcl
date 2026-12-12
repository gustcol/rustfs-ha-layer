# OpenBao seal stanza for Google Cloud KMS. Provider specific values come from the environment:
#   GOOGLE_APPLICATION_CREDENTIALS   path of a mounted service account key file (mode 600), or
#                                    leave unset on GCE/GKE and use the attached identity
#   GOOGLE_PROJECT, GOOGLE_REGION    project and location of the key ring
#   VAULT_GCPCKMS_SEAL_KEY_RING, VAULT_GCPCKMS_SEAL_CRYPTO_KEY
# Needs a symmetric ENCRYPT_DECRYPT key; the seal calls Encrypt and Decrypt on the crypto key.
seal "gcpckms" {
}
