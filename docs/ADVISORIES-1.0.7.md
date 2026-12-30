# Upstream security advisories mapped to RustFS 1.0.7

**The pinned RustFS 1.0.7 is affected by nine advisories published on 2026-12-21.** The advisories say 1.1.0
fixes all of them. This layer has not been tested in full on 1.1.0 yet and still pins 1.0.7.

## Advisories that affect 1.0.7

"Exposed" means a configuration of this layer, as shipped or as its documents describe, can be hit.

| Advisory | Severity | What it is | Exposed? |
| --- | --- | --- | --- |
| [GHSA-5w3q-7xwp-p66h](https://github.com/rustfs/rustfs/security/advisories/GHSA-5w3q-7xwp-p66h) | high | A bucket policy could override an explicit IAM deny | Yes, if you deny an S3 action in an IAM policy and a bucket policy grants it. Reproduced on the pinned 1.0.7; 1.1.0 refuses. The shipped policies deny no S3 action and the consumer application key cannot set bucket policies. In the same test the Deny of `sts:*` held on both versions. |
| [GHSA-j5h3-x9gm-6wg3](https://github.com/rustfs/rustfs/security/advisories/GHSA-j5h3-x9gm-6wg3) | high | Swift bulk operations skipped the container write check | No: Swift is a build feature that is neither a default nor in the upstream release build. Checked in the source, not against the image. |
| [GHSA-qfcc-546r-4946](https://github.com/rustfs/rustfs/security/advisories/GHSA-qfcc-546r-4946) | high | Console PDF preview could run other content | No with the shipped compose files and chart, which turn the console off. Yes if you turn it on. Some test scripts start a throwaway node without that setting. |
| [GHSA-f2x7-m8gh-p9q7](https://github.com/rustfs/rustfs/security/advisories/GHSA-f2x7-m8gh-p9q7) | medium | Staged multipart uploads could exceed a bucket quota | Only with a bucket hard quota. The layer sets none. |
| [GHSA-552w-rwrw-7vcg](https://github.com/rustfs/rustfs/security/advisories/GHSA-552w-rwrw-7vcg) | medium | A tier bucket name could redirect outbound requests | Only if an administrator configures a remote storage tier. The layer configures none. |
| [GHSA-273p-cwvc-x8f8](https://github.com/rustfs/rustfs/security/advisories/GHSA-273p-cwvc-x8f8) | medium | An incomplete legal hold update could clear a hold | Yes if you use Object Lock legal holds. The layer sets none outside the two-site tests. |
| [GHSA-8j3r-vh3g-cf53](https://github.com/rustfs/rustfs/security/advisories/GHSA-8j3r-vh3g-cf53) | medium | Policy variables could widen a resource match | Only with policy variables such as `${aws:username}`. The shipped policies use none. |
| [GHSA-6q2w-qq72-9qxc](https://github.com/rustfs/rustfs/security/advisories/GHSA-6q2w-qq72-9qxc) | medium | Table catalog credentials could outlive an identity change | The layer does not configure or use the table catalog. Whether it answers without configuration: not checked. |
| [GHSA-q3g5-fj37-x2h4](https://github.com/rustfs/rustfs/security/advisories/GHSA-q3g5-fj37-x2h4) | medium | Delete recovery could stall on unrelated child objects | Possibly, on any 1.0.5 to 1.0.7 deployment, whatever the configuration. Not reproduced. |

The patched image of the consumer profile carries the same 1.0.7 binary, so it is affected too. The 1.0.4 image of
the replica stacks is in the range of all of these except q3g5 and qfcc.

## First capture and method

This closes the "security advisories" gate of the go/no-go list for a single-application consumer: every published
advisory of the upstream project, mapped to the exact source of release 1.0.7 (upstream commit 03c8a1733, tag
1.0.7), with a verdict and the place in the code where the fix was read.

Captured on 2026-12-13 and extended on 2026-12-30. The list came from the public advisory endpoint of the upstream repository
(`repos/rustfs/rustfs/security-advisories`, read only). It held 44 published advisories and nothing in another
state; on 2026-12-30 it holds 53. The mapping is `scripts/consumer/advisories-1.0.7.json`; the raw list is kept with the acceptance evidence.

## Result

| Verdict | Count |
| --- | --- |
| Fixed in 1.0.7, verified | 44 |
| Not applicable and not verified | 0 |
| OPEN among the published advisories (the table above) | 9 |
| Not fixed upstream, outside the published list, mitigated for the service key (GHSA-m77q-r63m-pj89) | 1 |

33 of the 44 advisories touch authentication, IAM, policy or RPC. All 33 are verified as fixed in the code at the 1.0.7 tag.
Two verdicts rest on something other than the fork source: the two console advisories were read in the console bundle
embedded in the pinned image, and GHSA-w5fh-f8xh-5x3p was read in the s3s dependency, with its fix commit shown to be an
ancestor of the pinned revision.

The 44 of the first capture have affected ranges that end at 1.0.1 or earlier. The nine published later cover 1.0.7,
and `scripts/consumer/advisories-check.sh 1.0.7` now fails because of them.

## Items to read before a decision

1. **GHSA-m77q-r63m-pj89 is not fixed upstream and is not on the public list; it is mitigated for the service key.**
   STS session tokens are signed with the root secret, and AssumeRole is open to any authenticated key without an
   explicit Deny (sts.rs:252-256). Measured on a single-node stack of the pinned image: with the old init policy the
   service key got `200` and issued credentials; with the explicit `Deny sts:*` statement now in the init policy the same
   call answers `403 AccessDenied`, and put, get, list and delete as the service key still work. The init converges an
   existing policy ("updated", then "unchanged"). The acceptance run has a check for it, `item3.sts-denied`
   (`scripts/consumer/py/sts_check.py`), which also signs a control S3 request so a bad signature cannot pass for the
   denial. Any other key without a Deny can still call AssumeRole, so keep the check in the gate.
2. **Console advisories (GHSA-7gcx-wg4x-q9x6, GHSA-v9fg-3cr2-277j).** The console is not in the source tree, so the
   embedded bundle of the pinned image was read: PDF preview is chosen only for the exact content type `application/pdf`
   and other types go to an iframe with an empty sandbox. That matches the fix, but it is a string reading of minified
   code, for the amd64 image only. The console is also disabled in the profile (nothing listens on 9001). The image
   environment sets `RUSTFS_CONSOLE_CORS_ALLOWED_ORIGINS=*`, which matters only if the console is turned on.
3. **Published ranges that look wrong.** GHSA-xm99-m3gq-83g8 says fixed in 1.0.0, but its fix first appears in 1.0.1.
   GHSA-wfxj-ph3v-7mjf says fixed in 1.0.0-beta.9, but the destination-side copy-source policy condition first appears in
   1.0.5. Neither affects 1.0.7; both mean the upstream range is not reliable for older releases.
4. **GHSA-8cm2-h255-v749 has a residual part.** Secrets are masked in the credential debug output, but the second
   part of the advisory, a local patch of the S3 protocol library so the request body is not printed in debug logs, is
   not in the library revision pinned at the tag. Nothing in the server was found that prints a body, and the default log
   level is info. Keep the log level at info or above.
5. **Hidden advisories.** Drafts and embargoed advisories cannot be seen, so repeat the recheck on decision day and on
   upgrade day. GHSA-3p3x-734c-h5vx is named in the source but not on the public list; it is fixed upstream and concerns
   unused WebDAV and FTPS listeners.
6. **The internode RPC secret** (GHSA-r5qv-rc46-hv8q, GHSA-h956-rh7x-ppgj, GHSA-gw2x-q739-qhcr, GHSA-333v-68xh-8mmq) fails
   closed. When the root pair is still the default, the RPC secret resolves to nothing and RPC is refused
   (credentials.rs:266-267). Startup rejects a root access key under 3 bytes and a secret under 8
   (config_struct.rs:191-198). A default pair only logs a warning at startup (startup_server.rs:100) and is stopped only for RPC, so the root credentials
   must be real values, as the acceptance criteria already require.
7. A few fix commits are not pinned. For those the code was read at the tag and the evidence says so.

## Method

1. Fetch the list, save the raw JSON.
2. For each advisory take the affected range, the patched version and the fix reference named in the advisory. Where
   the advisory names no commit, search the upstream history in the release range for the change.
3. Check that the fix commit is an ancestor of the release commit, then read the fixed code in the file at the release
   commit and note the line. Where a fix was reworked or moved, the line of the current code is given, not the line in
   the original commit. Line numbers are at commit 03c8a1733.
4. Where the fix lives in a dependency (the S3 protocol library, GHSA-w5fh-f8xh-5x3p), read it at the revision pinned in
   `Cargo.toml` and `Cargo.lock`.
5. Apply the consumer feature list for exposure: one node, one disk, one bucket, one restricted key, no multipart, no
   server-side encryption, no replication, no versioning, internal network only, no console. Exposure is recorded
   next to the verdict but never replaces the check of the fix.

A verdict of "fixed" means the guard was read in the code at the tag. It does not mean the guard was exercised here:
the upstream regression tests named in `docs/testing/security-regressions.md` at the tag are the runtime proof, and
they were not run for this record.

## Table

"First release with fix" is the first release tag, in version order, that contains the fix commit (git tag --contains),
or, where no commit is pinned, the first tag where the guard exists in the code. It can differ from the published patched
version; the notes above name the cases that matter.

| Advisory | Severity | CVE | Title | Affected | Patched | First release with fix (verified) | Fix | Auth, IAM, policy or RPC | Evidence at 03c8a1733 | Exposure for this consumer |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| GHSA-cg33-pxfp-qcj3 | medium | none | RustFS: Versioned HeadObject and Object Tagging Bypass Version-Specific Authorization | <= 1.0.1 | 1.0.2 | 1.0.2 | 769b0d757 (private-fork merge) | yes | rustfs/src/storage/access.rs:1342 versioned_read_action; rustfs/src/storage/access.rs:1350 versioned_tagging_action | low: versioning and tagging unused |
| GHSA-xm99-m3gq-83g8 | high | none | RustFS 1.0.0-rc.5: an upload URL still reads any bucket, high severity | < 1.0.0 | 1.0.0 | 1.0.1 | 5eee2aaea (#7796); 703b1a5c9 (branch commit, not in the 1.0.7 history; the squash above is) | yes | rustfs/src/auth.rs:1260 reject_unsigned_amz_headers_on_sigv4_request (doc at 1241); rustfs/src/server/http.rs:1978 SigV4HeaderGuardLayer applied to the service | yes: header-signed SigV4 is how the SDK talks to the server |
| GHSA-wqmc-vjgv-jrpw | medium | none | SSE-C objects expose plaintext MD5 as ETag, allowing content recovery with only s3:ListBuc | = 1.0.0 | 1.0.2 | 1.0.2 | b77bd2687 (private-fork merge) | no | crates/rio/src/etag_reader.rs:54 new_encrypted; crates/rio/src/etag_reader.rs:155 | none: SSE-C unused |
| GHSA-rhg6-jrf2-29c4 | high | none | Alternate protocol listeners (WebDAV, FTP, SFTP) bypass bucket policies and condition-key  | <= 1.0.1 | 1.0.2 | 1.0.2 | 68ad1a1d7 (#8262) | yes | crates/protocols/src/ftps/driver.rs:127,188,198 authorize_operation; crates/protocols/src/webdav/driver.rs:530,668 | none: WebDAV, FTP and SFTP listeners unused |
| GHSA-g7fq-6xjm-mxf4 | medium | none | DeleteObjects writes delete markers at the resolved path of dot-segment keys, bypassing pr | <= 1.0.1 | 1.0.2 | 1.0.2 | 956c1cf02 (private-fork merge) | no | crates/ecstore/src/store/object.rs:6079 batch delete validation; crates/ecstore/src/store/object.rs:11371 regression test batch_delete_rejects_dot_segments | low: DeleteObjects not used by the app |
| GHSA-gjph-xcgw-4p7w | medium | none | PutObject with ?versionId= lets a writer overwrite an existing object version without Dele | <= 1.0.1 | 1.0.2 | 1.0.2 | 8b9d44110 (private-fork merge) | yes | rustfs/src/storage/options.rs:386 rejects client-chosen version id without replication authorization; rustfs/src/storage/options.rs:225 | low: versioning unused |
| GHSA-28w4-rp2p-636w | high | none | Object Lock COMPLIANCE bypass: force-deleting a bucket destroys retained objects in RustFS | = 1.0.0 | 1.0.2 | 1.0.2 | 44ce8d114 (private-fork merge) | no | crates/ecstore/src/store/bucket.rs:1627 Configured lock state refuses force delete; crates/ecstore/src/bucket/object_lock/objectlock_sys.rs:45 ensure_recursive_force_delete_allowed_for_state | none: Object Lock and force delete unused |
| GHSA-9wgh-5r68-49p7 | medium | none | AWS policy variable resolution can loop forever (`resolve_single_pass`), hanging a worker  | = 1.0.1 | 1.0.2 | 1.0.2 | 03e775947 (private-fork merge) | yes | crates/policy/src/policy/variables.rs:258 resolve_aws_variables_with_depth (depth bound); crates/policy/src/policy/variables.rs:280 resolve_single_pass | low: policy variables not used by the one-key policy |
| GHSA-q23w-fp7p-472v | medium | none | PutObjectRetention: policy conditions read the request header, the handler applies the req | <= 1.0.1 | 1.0.2 | 1.0.2 | 99af59a91 (private-fork merge) | yes | rustfs/src/storage/access.rs:3802 put_object_retention calls set_requested_object_lock_retention before authorizing; rustfs/src/storage/access.rs:1053-1057 the body retention replaces the header value for the policy decision | none: Object Lock unused |
| GHSA-g8w9-qw9q-fghr | medium | none | Unsigned `x-amz-*` request headers are honoured on presigned uploads, letting an untrusted | <= 1.0.0-rc.5 | 1.0.0 | 1.0.0-rc.6 | d6bb61d42 (#7425) | yes | rustfs/src/auth.rs:1353 reject_unsigned_amz_headers_on_presigned_request (doc at 1329); rustfs/src/server/layer.rs:1870 | low: presigned URLs not used |
| GHSA-g3vq-vv42-f647 | medium | CVE-2026-73287 | FTPS MKD bypasses IAM CreateBucket authorization | <= 1.0.0-beta.11 | 1.0.0-beta.12 | 1.0.0-beta.12 | 92f83bfe1 (private-fork merge) | yes | crates/protocols/src/ftps/driver.rs:632-652 mkd authorizes S3Action::CreateBucket; crates/protocols/src/ftps/driver.rs:842 regression test | none: FTPS unused |
| GHSA-5w8r-p896-6vq2 | high | CVE-2026-73285 | OPA policy plugin omits ExistingObjectTag conditions, allowing tag-based authorization pol | >= 1.0.0-alpha.64, <= 1.0.0-beta.12 | 1.0.0-rc.1 | 1.0.0-rc.1 | 98d361961 (#5648) | yes | crates/iam/src/sys.rs:94-104 PolicyPluginState::prepared_iam_auth (needs_existing_object_tag true when the plugin is ready, Deny while it initializes or failed); crates/iam/src/sys.rs:1713-1744 prepare_auth consults the plugin state first; plugin-attempt credentials never skip it | none: no OPA policy plugin |
| GHSA-v9cp-qfw9-9pfp | high | CVE-2026-73289 | ForAllValues/ForAnyValue negated string conditions are transposed, inverting IAM and bucke | <= 1.0.0-beta.11 | 1.0.0-beta.12 | 1.0.0-beta.12 | 92f83bfe1 (private-fork merge) | yes | crates/policy/src/policy/function/string.rs:28-54; crates/policy/src/policy/function/condition.rs:24,225 | low: quantified negation operators unused |
| GHSA-6r96-hmgc-726c | high | CVE-2026-73286 | Request headers can populate server-derived IAM condition keys, letting a caller satisfy i | <= 1.0.0-beta.11 | 1.0.0-beta.12 | 1.0.0-beta.12 | 92f83bfe1 (private-fork merge) | yes | rustfs/src/auth.rs:888 is_reserved_condition_key; crates/policy/src/policy/function/key_name.rs:128 is_server_derived | low: headers cannot set server-derived condition keys |
| GHSA-x298-9x87-fvjq | medium | CVE-2026-73290 | Anonymous ListObjectVersions bypasses RestrictPublicBuckets through the ListBucket fallbac | <= 1.0.0-beta.11 | 1.0.0-beta.12 | 1.0.0-beta.12 | 92f83bfe1 (private-fork merge) | yes | rustfs/src/storage/access.rs:1903-1925 ListBucketVersions fallback stays inside the public-access gate (restrict_public_buckets at 1925) | none: no public buckets |
| GHSA-j548-9grx-fh4f | high | CVE-2026-73288 | Object Lock (WORM) protections are treated as absent when bucket metadata cannot be read,  | <= 1.0.0-beta.12 | 1.0.0-rc.1 | 1.0.0-rc.1 | 98d361961 (#5648) | no | crates/ecstore/src/bucket/object_lock/objectlock_sys.rs:45-54,377 fabricated metadata is not authoritative; crates/ecstore/src/bucket/lifecycle/object_lock_boundary.rs:16 | none: Object Lock unused |
| GHSA-3ppv-fx5m-m749 | medium | CVE-2026-73265 | Version-specific object reads authorize the non-version action | <= 1.0.0-beta.10 | 1.0.0-beta.11 | 1.0.0-beta.11 | 816656170 (#5142) | yes | rustfs/src/storage/access.rs:1332-1346 versioned_read_action; rustfs/src/storage/access.rs:2680,3254,3911 call sites | low: versioning unused |
| GHSA-5354-r3w2-34m8 | high | CVE-2026-73284 | Critical Privilege Escalation: AddServiceAccount Handler Allows Creation of Root-Parent Se | < 1.0.0-beta.11 | 1.0.0-beta.11 | 1.0.0-beta.11 | 9866f68d8 (#5141); b94bf874b (#5144 guard test) | yes | rustfs/src/admin/handlers/service_account.rs:153 add_service_account_parent_within_scope; rustfs/src/admin/handlers/service_account.rs:433-439 call site | low: no service accounts or admin delegation used |
| GHSA-7gcx-wg4x-q9x6 | critical | CVE-2026-62378 | Incomplete fix: Critical Stored XSS in Preview Modal leading to Administrative Account Tak | >= 1.0.0-alpha.86, <= 1.0.0-beta.8 | >= 1.0.0-beta.9 | not determined | console project (separate repository); not pinned | yes | the pinned image (amd64 manifest d56a18b7, config 4e6d414b) embeds a Next.js console in /usr/bin/rustfs, read from the binary: PDF preview is chosen only when the content type is exactly application/pdf (q=Q&&"application/pdf"===z), with no file-extension test; the same bundle sends every other unrecognized type to an iframe with sandbox="" (not an extension-based PDF path) | none: console disabled in the consumer profile and never published |
| GHSA-f5cv-v44x-2xgf | medium | CVE-2026-55838 | Missing admin authorization on /rustfs/admin/v3/metrics allows any authenticated user to r | >= 1.0.0-alpha.1, <= 1.0.0-beta.8 | >= 1.0.0-beta.9 | 1.0.0-beta.9 | not pinned (fix is in the 1.0.0-beta.9 range) | yes | rustfs/src/admin/handlers/realtime.rs:222-226 MetricsHandler calls authorize_metrics_request | none: admin API not exposed |
| GHSA-796f-j7xp-hwf4 | high | CVE-2026-55188 | ListRemoteTargetHandler authorization bypass leaks replication target credentials | >= 1.0.0-alpha.1, <= 1.0.0-beta.8 | >= 1.0.0-beta.9 | 1.0.0-beta.9 | not pinned (fix is in the 1.0.0-beta.9 range) | yes | rustfs/src/admin/handlers/replication.rs:633 validate_replication_admin_request; rustfs/src/admin/handlers/replication.rs:998 ListRemoteTargetHandler authorizes GetBucketTargetAction | none: replication unused |
| GHSA-3g29-xff2-92vp | high | CVE-2026-55189 | FTP frontend skips IAM authorization on object reads | >= 1.0.0-alpha.1, <= 1.0.0-beta.8 | >= 1.0.0-beta.9 | 1.0.0-beta.9 | d60deba9b (#3347) | yes | crates/protocols/src/ftps/driver.rs:464-468 GetObject authorized before the read; crates/protocols/src/ftps/driver.rs:188,198 list and delete | none: FTP unused |
| GHSA-f4vq-9ffr-m8m3 | high | CVE-2026-49991 | RustFS Snowball Auto-Extract: Path Traversal allows cross-bucket object injection | >= 1.0.0-alpha.1, <= 1.0.0-beta.8 | >= 1.0.0-beta.9 | 1.0.0-beta.6 | ff28b7908 (#6942) | no | rustfs/src/app/object/extract.rs:1188 validate_extract_relative_path; rustfs/src/app/object/extract.rs:1051 | low: Snowball auto-extract unused; a writer with the one key could still send the header |
| GHSA-x5xv-223c-8vm7 | medium | CVE-2026-46685 | Reflective CORS with credentials on RustFS S3 listener | <= 1.0.0-beta.1 | >= 1.0.0-beta.2 | 1.0.0-beta.2 | eb23710d2 (#2774) | no | rustfs/src/server/layer.rs:2360-2380 credentials header only for allow-listed origins; crates/config/src/constants/console.rs:15-20 | low: internal network only, no browsers |
| GHSA-xp32-gxq2-3v52 | low | CVE-2026-47136 | Unauthenticated RustFS console license endpoint exposes license metadata | <= 1.0.0-beta.1 | >= 1.0.0-beta.2 | 1.0.0-beta.2 | eb23710d2 (#2774) | no | rustfs/src/admin/console.rs:317-321 license_handler returns coarse status only | none: console disabled |
| GHSA-923g-jp7v-f97f | high | CVE-2026-45041 | Hard-coded RSA private key in license verifier permits arbitrary license forgery | >= 1.0.0-alpha.1, <= 1.0.0-beta.1 | >= 1.0.0-beta.2 | 1.0.0-beta.2 | eb23710d2 (#2774) | no | rustfs/src/license.rs:51-53,94-111 only a public key, taken from the environment; crates/crypto/src/license_token.rs:78-98 RSA-PSS verification with that public key | none: licensing unused |
| GHSA-8cm2-h255-v749 | low | CVE-2026-45040 | Sensitive Information Leakage (SessionToken and SecretAccessKey) in RustFS Logs [Debug Mod | <= 1.0.0-beta.1 | >= 1.0.0-beta.2 | 1.0.0-beta.2 | 66c38b629 (#2773) | yes | crates/credentials/src/credentials.rs:375-380 secret_key and session_token masked in Debug; rustfs/src/admin/handlers/sts.rs:95-98 | low: only at debug log level |
| GHSA-wfxj-ph3v-7mjf | high | CVE-2026-45042 | UploadPartCopy Does Not Enforce Destination Bucket Policy on Copy Source | >= 1.0.0-alpha.1, <= 1.0.0-beta.8 | >= 1.0.0-beta.9 | 1.0.5 | not pinned: the x-amz-copy-source policy condition first appears in release 1.0.5 | yes | rustfs/src/storage/access.rs:977-978 x-amz-copy-source condition key; rustfs/src/storage/access.rs:3902 and 2671 RequestedCopySource set for UploadPartCopy and CopyObject | none: multipart and copy unused |
| GHSA-566f-q62r-wcr8 | critical | CVE-2026-45043 | ImportIam Allows Creation of Backdoor Service Accounts Under Any Parent Including Root | >= 1.0.0-alpha.1, <= 1.0.0-beta.8 | >= 1.0.0-beta.9 | 1.0.0-beta.2 | 66c38b629 (#2773) | yes | rustfs/src/admin/handlers/user.rs:165 imported_service_account_parent_allowed; rustfs/src/admin/handlers/user.rs:185,1124 | none: ImportIam unused |
| GHSA-8784-9m7f-c6p6 | medium | CVE-2026-45044 | Authentication bypass in /profile/cpu and /profile/memory allows unauthenticated access to | >= 1.0.0-alpha.1, <= 1.0.0-beta.8 | >= 1.0.0-beta.9 | 1.0.0-beta.2 | 66c38b629 (#2773) | yes | rustfs/src/admin/handlers/profile.rs:24-29 authorize_profile_request; rustfs/src/admin/route_policy.rs:166-167 | none: admin API not exposed |
| GHSA-r5qv-rc46-hv8q | high | CVE-2026-45039 | Internode RPC HMAC secret falls back to public default credential, enabling peer impersona | >= 1.0.0-alpha.1, <= 1.0.0-beta.1 | >= 1.0.0-beta.2 | 1.0.0-beta.2 | 66c38b629 (#2773); eb8868397 (#2781) | yes | crates/ecstore/src/cluster/rpc/http_auth.rs:600-612 resolve_shared_secret rejects the default key; crates/ecstore/src/cluster/rpc/http_auth.rs:2097 verify_rpc_signature | yes in principle: internode RPC secret; single node, but the secret must not be the default |
| GHSA-mm2q-qcmx-gw4w | high | none | ListServiceAccount authorizes against wrong admin action, enabling cross-user enumeration  | <= 1.0.0-alpha.91 | 1.0.0-alpha.98 | 1.0.0-alpha.98 | fa1554be7 (#2640) | yes | rustfs/src/admin/handlers/service_account.rs:1013-1021 cross-user listing authorized by ListServiceAccountsAdminAction | none: service accounts unused |
| GHSA-pfcq-4gjr-6gjm | medium | CVE-2026-40937 | Missing admin authorization on notification target endpoints allows unauthenticated config | <= 1.0.0-alpha.93 | 1.0.0-alpha.94 | 1.0.0-alpha.94 | e160633ac (#2508) | yes | rustfs/src/admin/handlers/event.rs:333,401-405,471; rustfs/src/admin/handlers/audit.rs:217-221 | none: notification targets unused |
| GHSA-mx42-j6wv-px98 | medium | CVE-2026-39360 | Authorization bypass in multipart UploadPartCopy enables cross-bucket object exfiltration | >= 1.0.0-alpha.1, < 1.0.0-alpha.91 | alpha.90 | 1.0.0-alpha.91 | 97b06afd6 (#2411) | yes | rustfs/src/storage/access.rs:3888-3913 | none: multipart and copy unused |
| GHSA-v9fg-3cr2-277j | critical | CVE-2026-27822 | Critical Stored XSS in Preview Modal leading to Administrative Account Takeover | < 1.0.0-alpha.82 | 1.0.0-alpha.83 | not determined | console project PR 71 (separate repository) | yes | the pinned image (amd64 manifest d56a18b7, config 4e6d414b) embeds a Next.js console in /usr/bin/rustfs, read from the binary: PDF preview is chosen only when the content type is exactly application/pdf (q=Q&&"application/pdf"===z), with no file-extension test; the same bundle sends every other unrecognized type to an iframe with sandbox="" (not an extension-based PDF path) | none: console disabled in the consumer profile and never published |
| GHSA-w5fh-f8xh-5x3p | high | CVE-2026-27607 | Missing Post Policy Validation leads to Arbitrary Object Write | 1.0.0-alpha.56 - 1.0.0-alpha.82 | alpha.83 | 1.0.0-alpha.83 | s3s dad62090e (feat(s3s): post policy, #470, 2026-02-03), external | no | Cargo.toml:330 s3s pinned to rev 5761ddfe4; GitHub compare: dad62090e is an ancestor of 5761ddfe4; it is also an ancestor of 7b8e22b49 (pinned by alpha.83) and not of 3cdb3fe22 (pinned by alpha.82) | none: browser POST uploads unused |
| GHSA-fc6g-2gcp-2qrq | medium | CVE-2026-21862 | SourceIp bypass via spoofed X-Forwarded-For/Real-IP headers | >= 0.1.0-alpha.13, <= 0.1.0-alpha.77 | >= 0.1.0-alpha.78 | 1.0.0-alpha.78 | b4ba62fa3 (#1306); de4a3fa76 (#1356) | yes | rustfs/src/auth.rs:566-569 policy_source_ip uses client info or socket address; rustfs/src/admin/auth.rs:298 policy_source_addr | none: no SourceIp conditions |
| GHSA-r54g-49rx-98cr | low | CVE-2026-24762 | Sensitive Credentials Logged in Plaintext | alpha.13 - alpha.81 | alpha.82 | 1.0.0-alpha.82 | 2108c4ad2 (#1619) | no | crates/credentials/src/credentials.rs:375-380; rustfs/src/admin/handlers/sts.rs:95-96 | low |
| GHSA-333v-68xh-8mmq | low | CVE-2026-22782 | RPC signature verification logs shared secret | >= 1.0.0-alpha.1, <= 1.0.0-alpha.79 | 1.0.0-alpha.80 | 1.0.0-alpha.80 | 6b2eebee1 (#1466) | yes | crates/ecstore/src/cluster/rpc/http_auth.rs:665 redacted_rpc_path; crates/ecstore/src/cluster/rpc/http_auth.rs:614-620 error path logs no secret | low: RPC signature logging |
| GHSA-xgr5-qc6w-vcg9 | medium | CVE-2026-22043 | rustfs IAM deny_only Short-Circuit Allows Privilege Escalation via Service Account Minting | alpha.13 - alpha.78 | alpha.79 | 1.0.0-alpha.79 | 356dc7e0c (#1401) | yes | rustfs/src/admin/handlers/service_account.rs:408-423 creation needs an explicit Allow of CreateServiceAccountAdminAction (deny_only false); rustfs/src/admin/handlers/user.rs:112-120 should_check_deny_only: service accounts never, temporary credentials only for their own parent | none: service accounts unused |
| GHSA-vcwh-pff9-64cc | medium | CVE-2026-22042 | rustfs IAM Incorrect Authorization in ImportIam Allows Privilege Escalation | All versions | alpha.79 | 1.0.0-alpha.79 | b95bee64b (#1402); 66c38b629 (#2773) | yes | rustfs/src/admin/handlers/user.rs:1118-1124 imported service accounts checked against parent scope | none: ImportIam unused |
| GHSA-gw2x-q739-qhcr | critical | CVE-2025-69255 | RustFS gRPC GetMetrics deserialization panic enables remote DoS | >= 0.1.0-alpha.13, <= 0.1.0-alpha.77 | >= 0.1.0-alpha.78 | 1.0.0-alpha.78 | eb33e82b5 (#1291) | yes | rustfs/src/storage/rpc/node_service/metrics.rs:35-60 invalid metric_type is rejected without panic; rustfs/src/storage/rpc/node_service.rs:2214 get_metrics entry and :12648 invalid input test | yes in principle: internode RPC; panic fix |
| GHSA-pq29-69jg-9mxc | high | CVE-2025-68705 | RustFS Path Traversal Vulnerability | alpha.13 - alpha.78 | alpha.79 | 1.0.0-alpha.79 | ab752458c (#1387) | no | crates/ecstore/src/disk/local.rs:12924-12927 local_disk_object_path checks the final path; crates/ecstore/src/bucket/utils.rs:110 has_bad_path_component | low: key validation |
| GHSA-h956-rh7x-ppgj | medium | CVE-2025-68926 | gRPC Hardcoded Token Authentication Bypass - Reproduction Report | alpha.13 - alpha.77 | alpha.78 | 1.0.0-alpha.78 | 5660208e8 (#1391 RPC auth refactor) | yes | crates/ecstore/src/cluster/rpc/http_auth.rs:600-612 no built-in token, default key rejected; crates/ecstore/src/cluster/rpc/http_auth.rs:2097 verify_rpc_signature | yes in principle: gRPC node service auth |

Package names: all advisories are against the server package except GHSA-9wgh-5r68-49p7, which is against the policy
crate; its range was compared with the server tag.

## How to rerun

```sh
scripts/consumer/advisories-check.sh 1.0.7            # live fetch with gh, read only
scripts/consumer/advisories-check.sh -i saved.json 1.0.7   # against a saved copy of the list
scripts/consumer/advisories-check.sh 1.0.8            # on upgrade day, with a mapping for the new tag
```

The check prints one line per problem and exits 1 when an advisory is missing from the mapping, a published range or
patched version differs from the mapping, the range includes the version under test, or the mapping holds an open
verdict. It exits 2 when the list cannot be fetched or a range cannot be parsed. A new advisory therefore forces a new
row in the mapping before the check passes again.

On upgrade day, copy the mapping, add the rows for new advisories, and repeat steps 2 to 5 of the method for them
against the new tag. Rows that are already fixed should also be spot checked, since refactors move code.

The check needs the `gh` command logged in to an account that can read public repositories, and Python 3. It cannot see
drafts or embargoed advisories.
