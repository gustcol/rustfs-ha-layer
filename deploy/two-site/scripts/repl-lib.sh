#!/usr/bin/env bash
# Replication wiring helpers. Source after lib.sh; do not run directly.

POLICIES=compose/policies
POLICY_FILE=${POLICY_FILE:-$POLICIES/replication-target.json}

relay_port_for() { if [ "$1" = a ]; then echo "$RELAY_PORT_A"; else echo "$RELAY_PORT_B"; fi; }

# setup_dest_user DEST BUCKET_PATTERN: policy + user for the replication target on DEST
setup_dest_user() {
  local dest=$1 pattern=$2
  s3 "$dest" addpolicy --name twosite-repl --policy-file "$POLICY_FILE" --bucket-name "$pattern"
  s3 "$dest" adduser --user-creds "$dest-repl"
  s3 "$dest" attach --name twosite-repl --user-creds "$dest-repl"
}

# create_versioned_bucket SITE BUCKET
create_versioned_bucket() {
  s3 "$1" raw PUT "/$2" --status-only >/dev/null
  s3 "$1" raw PUT "/$2?versioning" \
    --json '<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>Enabled</Status></VersioningConfiguration>' \
    --status-only >/dev/null
}

# reset_bucket SITE BUCKET: remove rule, targets, all versions and the bucket, then recreate it versioned
reset_bucket() {
  s3 "$1" wipebucket --bucket "$2" >/dev/null
  create_versioned_bucket "$1" "$2"
}

# add_target SRC DEST BUCKET: registers the remote target and prints its ARN
add_target() {
  local src=$1 dest=$2 bucket=$3 out
  out=$(s3 "$src" settarget --bucket "$bucket" --target-endpoint "https://$RELAY_GW:$(relay_port_for "$src")" \
    --target-creds "$dest-repl")
  echo "$out" | json_get body
}

# add_rule SRC BUCKET ARN RULE_ID [putrepl flags...]
add_rule() {
  local src=$1 bucket=$2 arn=$3 rid=$4
  shift 4
  s3 "$src" putrepl --bucket "$bucket" --arn "$arn" --rule-id "$rid" "$@"
}

# wire SRC DEST BUCKET [putrepl flags...]: target plus rule
wire() {
  local src=$1 dest=$2 bucket=$3 arn
  shift 3
  arn=$(add_target "$src" "$dest" "$bucket")
  add_rule "$src" "$bucket" "$arn" "$src-to-$dest" "$@"
}
