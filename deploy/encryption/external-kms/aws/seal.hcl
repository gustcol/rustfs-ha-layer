# OpenBao seal stanza for AWS KMS. Everything provider specific comes from the environment,
# so the same file works against the emulator and against a real account:
#   VAULT_AWSKMS_SEAL_KEY_ID   key id, ARN or alias/<name>
#   AWS_REGION                 region of the key
#   AWS_KMS_ENDPOINT           optional: VPC endpoint URL, or the emulator
#   AWS_SHARED_CREDENTIALS_FILE  path of a mounted credentials file (mode 600), or leave it
#                                unset and use an instance profile, ECS task role or IRSA
# From OpenBao 2.7 this seal is the external kms-aws plugin, pulled from its OCI image (pinned by
# digest) at the first start; see common/docker-compose.plugins.yml and docs/EXTERNAL-KMS.md.
plugin "kms" "awskms" {
  image = "ghcr.io/openbao/openbao-plugin-kms-aws:v0.1.1@sha256:24a0a1294385a34224848d0d6ff2c9287f9c9b0ded1de953cc539dc76ced160c"
}

# The plugin does not read AWS_SHARED_CREDENTIALS_FILE by itself, so the credentials file is named
# here (same path in the emulator and the real-account overlays). On EC2, ECS or EKS leave this
# line out and the SDK uses the instance profile, task role or IRSA. The key id, region and
# endpoint still come from the environment as above.
seal "awskms" {
  shared_creds_filename = "/run/secrets/aws/credentials"
}
