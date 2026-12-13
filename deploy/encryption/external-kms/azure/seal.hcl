# OpenBao seal stanza for Azure Key Vault. Provider specific values come from the environment:
#   VAULT_AZUREKEYVAULT_VAULT_NAME   name of the vault (the URL is https://<name>.<resource>/)
#   VAULT_AZUREKEYVAULT_KEY_NAME     name of the one RSA key used to wrap the root key
#   AZURE_AD_RESOURCE                DNS suffix, default vault.azure.net; managedhsm.azure.net for
#                                    Managed HSM
# and the authentication method (see docs/EXTERNAL-KMS.md):
#   VAULT_AZUREKEYVAULT_AUTH_METHOD  certificate | client_secret | managed_identity | workload_identity
# The key must be an RSA key; the seal calls wrapKey and unwrapKey with RSA-OAEP-256.
# From OpenBao 2.7 this seal is the external kms-azure plugin, pulled from its OCI image (pinned
# by digest) at the first start; see common/docker-compose.plugins.yml and docs/EXTERNAL-KMS.md.
plugin "kms" "azurekeyvault" {
  image = "ghcr.io/openbao/openbao-plugin-kms-azure:v0.1.1@sha256:505c99420e6c55722f7892e0ab367ab36712ddd54fe554c80b225e405e3f3a78"
}

seal "azurekeyvault" {
}
