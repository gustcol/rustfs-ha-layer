#!/usr/bin/env bash
# Test 10: IAM and bucket-setting sync from A to B, and what promotion looks like
# after a sync. Requires t1_setup.sh a2b.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=repl-lib.sh
. "$here/repl-lib.sh"

sync() { ra python3 scripts/iam-sync.py "$@"; }

log "state on A: policy, user, group with a policy, a service account with caller-chosen keys"
s3 a addpolicy --name twosite-app --policy-file compose/policies/app-readwrite.json --bucket-name "$BUCKET*"
s3 a adduser --user-creds a-app
s3 a attach --name twosite-app --user-creds a-app
s3 a raw PUT /rustfs/admin/v3/update-group-members --json '{"group":"devs","members":[],"groupStatus":"enabled","isRemove":false}' >/dev/null
s3 a raw PUT '/rustfs/admin/v3/set-user-or-group-policy?policyName=twosite-app&userOrGroup=devs&isGroup=true' >/dev/null
ra python3 - <<'PY'
import json, os, secrets
import s3tool as t
ep = t.endpoints()
a = t.Client(ep["A_ENDPOINT"], *t.creds("a-root"), ca=ep["CA"])
ak, _ = t.creds("a-app")
home = os.environ["TWOSITE_HOME"]
sak, ssk = "SVC" + secrets.token_hex(8).upper(), secrets.token_hex(20)
fd = os.open(home + "/creds/a-svc.env", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, ("ACCESS_KEY=%s\nSECRET_KEY=%s\n" % (sak, ssk)).encode())
os.close(fd)
r = a.request("PUT", "/rustfs/admin/v3/add-service-account", {}, {"content-type": "application/json"},
              json.dumps({"targetUser": ak, "accessKey": sak, "secretKey": ssk}).encode())
print("add-service-account: HTTP", r.status)
PY

log "bucket settings on A that do not replicate: lifecycle, CORS, tags, default encryption (AES256), a bucket policy"
s3 a raw PUT "/$BUCKET?lifecycle" --json '<LifecycleConfiguration><Rule><ID>expire-tmp</ID><Status>Enabled</Status><Filter><Prefix>tmp/</Prefix></Filter><Expiration><Days>30</Days></Expiration></Rule></LifecycleConfiguration>' --status-only
s3 a raw PUT "/$BUCKET?cors" --json '<CORSConfiguration><CORSRule><AllowedOrigin>https://app.example</AllowedOrigin><AllowedMethod>GET</AllowedMethod><AllowedHeader>*</AllowedHeader></CORSRule></CORSConfiguration>' --status-only
s3 a raw PUT "/$BUCKET?tagging" --json '<Tagging><TagSet><Tag><Key>team</Key><Value>core</Value></Tag></TagSet></Tagging>' --status-only
s3 a raw PUT "/$BUCKET?policy" --json "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Deny\",\"Principal\":{\"AWS\":[\"*\"]},\"Action\":[\"s3:DeleteBucket\"],\"Resource\":[\"arn:aws:s3:::$BUCKET\"]}]}" --status-only

log "before the sync: the application credentials against B"
s3 b put --cred a-app --bucket "$BUCKET" --key t10/before --data x | tee "$RESULTS_LOCAL/t10-before.json" || true

log "plan, apply, plan"
sync all plan | tee "$RESULTS_LOCAL/t10-plan.txt" || true
t0=$(now)
sync all apply | tee "$RESULTS_LOCAL/t10-apply.txt" || true
python3 -c "print('sync took %.1f s' % (__import__('time').time() - $t0))" | tee -a "$RESULTS_LOCAL/t10-apply.txt"
sync all plan | tee "$RESULTS_LOCAL/t10-plan-after.txt"

log "promotion after the sync: the unchanged application user, and the service account, write to B at once"
s3 b put --cred a-app --bucket "$BUCKET" --key t10/after-sync --data "written by the synced user on B" | tee "$RESULTS_LOCAL/t10-after.json"
s3 b put --cred a-svc --bucket "$BUCKET" --key t10/after-sync-svc --data "written by the synced service account on B" \
  | tee "$RESULTS_LOCAL/t10-after-svc.json"

log "idempotence and drift: change a policy and add a user on A, sync again, then run apply twice"
ra python3 - <<'PY'
import json
import s3tool as t
ep = t.endpoints()
a = t.Client(ep["A_ENDPOINT"], *t.creds("a-root"), ca=ep["CA"])
doc = json.load(open("compose/policies/app-readwrite.json"))
doc["Statement"][0]["Action"] = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
body = json.dumps(doc).replace("__BUCKET__", "twosite*")
print("policy change:", a.request("PUT", "/rustfs/admin/v3/add-canned-policy", {"name": "twosite-app"}, {"content-type": "application/json"}, body.encode()).status)
PY
sync iam plan || true
log "apply (first)"
sync all apply || true
log "apply (second, expect no changes)"
sync all apply
