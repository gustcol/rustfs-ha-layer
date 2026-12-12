# OpenBao seal stanza for AWS KMS. Everything provider specific comes from the environment,
# so the same file works against the emulator and against a real account:
#   VAULT_AWSKMS_SEAL_KEY_ID   key id, ARN or alias/<name>
#   AWS_REGION                 region of the key
#   AWS_KMS_ENDPOINT           optional: VPC endpoint URL, or the emulator
#   AWS_SHARED_CREDENTIALS_FILE  path of a mounted credentials file (mode 600), or leave it
#                                unset and use an instance profile, ECS task role or IRSA
# OpenBao 2.6.x ships this seal built in and logs a deprecation warning; from 2.7 it is an
# external plugin (see docs/EXTERNAL-KMS.md).
seal "awskms" {
}
