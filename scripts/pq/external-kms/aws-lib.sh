#!/usr/bin/env bash
# Helpers for the AWS profiles run against the moto emulator. Source after lib.sh.
# shellcheck disable=SC2034

AWS_REGION_T="us-east-1"
MOTO_ACCOUNT="123456789012"

# moto_auth <inf|0>: "inf" turns IAM enforcement off (setup window), "0" turns it on.
moto_auth() {
  docker run --rm --network "${XK_NET}" --entrypoint curl "${TOOLS_IMAGE}" -sf -X POST \
    -H 'Content-Type: text/plain' --data-binary "$1" http://moto:5000/moto-api/reset-auth >/dev/null
}

# moto_aws <access-key-file-dir|-> <aws args...>: AWS CLI against moto. With "-" the call is
# unauthenticated setup traffic (dummy values; moto ignores them while enforcement is off).
# With a directory, that directory's "credentials" file is mounted and used.
moto_aws() {
  local cred="$1"
  shift
  if [ "${cred}" = "-" ]; then
    docker run --rm --network "${XK_NET}" -e AWS_ACCESS_KEY_ID=setup -e AWS_SECRET_ACCESS_KEY=setup \
      -e AWS_DEFAULT_REGION="${AWS_REGION_T}" -e AWS_EC2_METADATA_DISABLED=true \
      "${AWSCLI_IMAGE}" --endpoint-url http://moto:5000 "$@"
  else
    docker run --rm --network "${XK_NET}" -v "${cred}:/cred:ro" -e AWS_SHARED_CREDENTIALS_FILE=/cred/credentials \
      -e AWS_DEFAULT_REGION="${AWS_REGION_T}" -e AWS_EC2_METADATA_DISABLED=true \
      "${AWSCLI_IMAGE}" --endpoint-url http://moto:5000 "$@"
  fi
}
# moto_admin <aws args...>: run with enforcement briefly off, then back on.
moto_admin() {
  local rc
  moto_auth inf
  moto_aws - "$@"
  rc=$?
  moto_auth 0
  return ${rc}
}

moto_ready() {
  docker run --rm --network "${XK_NET}" --entrypoint curl "${TOOLS_IMAGE}" -sf http://moto:5000/moto-api/ >/dev/null
}

# moto_policy_json <template> <key-arn>: render an IAM policy template for moto. moto 5.x does
# not match a key ARN in the Resource element of a KMS statement (checked in this work:
# a statement naming the key ARN denied its own allowed actions), so the Resource is widened
# to "*" for the emulator run only. The shipped policy files keep the key ARN.
moto_policy_json() {
  sed 's#"@KEY_ARN@"#"*"#' "$1"
}

# moto_make_user <user> <policy-template> <outfile>: IAM user with the rendered policy and one
# access key, written as a shared credentials file (mode 600) without printing it.
moto_make_user() {
  local user="$1" tpl="$2" out="$3" keys ak sk
  moto_admin iam create-user --user-name "${user}" >/dev/null || return 1
  moto_admin iam put-user-policy --user-name "${user}" --policy-name p \
    --policy-document "$(moto_policy_json "${tpl}")" >/dev/null || return 1
  moto_new_key "${user}" "${out}"
}
# moto_new_key <user> <outfile>: issue an access key and write the credentials file.
moto_new_key() {
  local keys ak sk
  keys="$(moto_admin iam create-access-key --user-name "$1" --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text)" || return 1
  ak="$(printf '%s' "${keys}" | cut -f1)"
  sk="$(printf '%s' "${keys}" | cut -f2)"
  ( umask 077; printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "${ak}" "${sk}" >"$2" )
  chmod 600 "$2"
  printf '%s' "${ak}" >"$2.id"
  chmod 600 "$2.id"
}
