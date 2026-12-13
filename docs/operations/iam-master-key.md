# IAM master key

RustFS keeps IAM records (users with their secret keys, service accounts, policies, groups) as objects in its
system bucket on the data drives. In 1.0.7 those records are encrypted only when `RUSTFS_IAM_MASTER_KEY` is set.
Without it they are written as plain JSON, so a stolen disk, a snapshot or a backup yields the secret key of every
IAM user. The root credentials come from the environment and are not stored there.

The compose stacks and the Helm chart in this repository set the key through a file, not through the container
environment, so it does not show up in `docker inspect` or in the Pod spec.

## What the server does with the key

Read from the 1.0.7 source (`crates/iam/src/keyring.rs`, `crates/iam/src/store/object.rs`).

| Question | Answer |
|----------|--------|
| Format and length | Any non-empty string. Leading and trailing blanks are trimmed. It is used as a password: Argon2id derives the cipher key (AES-GCM or ChaCha20-Poly1305). There is no length check, so use at least 32 random characters, for example `openssl rand -hex 32`. The wrapper in this repository refuses anything shorter than 32. |
| Existing plaintext records after the key is set | They keep working. Every IAM read accepts plain JSON, and a record read in plaintext is rewritten encrypted in the background (lazy rewrite, guarded by the object's ETag). Nothing happens in one step: a record is only rewritten once something reads it. |
| Key set at start, records not decryptable | Depends on the record. A user record that cannot be decrypted is logged at warn level and treated as not found, the file stays on disk, and the server starts. A policy document that cannot be decrypted fails the IAM load ("load policy doc failed: crypto: decrypt failed"): the server stays up but degraded, retries every 30 seconds, and `/health/ready` returns 503. On Kubernetes, with every pod on a wrong key, no pod became Ready. |
| Key missing at start, records encrypted | The Helm chart wrapper and the compose wrapper refuse to start without a key file. If the server is started without the variable some other way, it behaves as in the row above for records it cannot read: users are missing, or IAM stays degraded. Root credentials still work where the server is ready. |
| Wrong key at start | Same as the first row. A wrong but well-formed key passes the wrapper's checks. One pod restarted with a wrong key while the other pods kept the right one became Ready on Kubernetes; do not rely on that. |
| Key restored | Records are readable again. Nothing was lost in the tests. |
| Rotation | `RUSTFS_IAM_MASTER_KEY_OLD_KEYS` (comma separated) lets the server still decrypt records written under earlier keys, and rewrites them under the current key on read. The wrapper in this repository sets it from the key file (see "Rotating the key"). |
| Two-factor auth | Enrollment is refused without the key. |

The consequence of a node that starts with the wrong key is the main operational risk. A node that comes up without the
key, or with a wrong one, serves requests as if the IAM users were gone. Do not create users on such a node:
a user created under the same name would overwrite the encrypted record. The compose wrapper and the chart wrapper
refuse to start when the key file is missing or short, which covers the usual mistake. They cannot detect a wrong
but well-formed key.

Keep the key where you keep the other secrets, and back it up separately from the data. A backup of the drives
without the key cannot be restored to working IAM users.

## Compose stacks

All four test stacks (`deploy/compose/*.yaml`) mount `iam-key-entrypoint.sh` and a secret file
and start the server through it. Create the key once, next to the compose files:

```bash
cd deploy/compose
(umask 027; openssl rand -hex 32 > .iam-master-key)
echo "RUSTFS_IAM_KEY_GID=$(id -g)" >> .env
```

A Compose file secret is a bind mount, so Compose ignores uid, gid and mode for it. The key file is mode 640 on the
host and the container reads it through the file's group: `RUSTFS_IAM_KEY_GID` must be that group id (the stacks
pass it with `group_add`). Use another file with `RUSTFS_IAM_MASTER_KEY_FILE`. `benchmark.sh` generates a key in a
private temporary directory for the run and removes it afterwards, unless you set the variable or have a
`.iam-master-key` file.

The 1.0.4 image used for the read-only replicas reads and writes encrypted IAM records the same way, and replicas
read records written by a 1.0.7 writer.

## Helm chart

`iamMasterKey.enabled` turns it on. Point `iamMasterKey.existingSecret` at a Secret that holds the key under
`iam-master-key` (or name another key with `existingSecretKey`), or pass `iamMasterKey.key` and let the chart create
the Secret (the value then lands in the Helm release data, so prefer the existing Secret). The chart mounts the key
at `/run/secrets/iam_master_key` with mode 0440 and relies on `podSecurityContext.fsGroup` (10001 by default) for
read access.

`values.yaml` leaves it off, so an upgrade does not change a running release by surprise. `values-production.yaml`
turns it on and rendering fails until a Secret or key is given.

```bash
kubectl create secret generic rustfs-iam-master-key \
  --from-literal=iam-master-key="$(openssl rand -hex 32)"
helm upgrade --install rustfs ./helm/rustfs-ha -f ./helm/rustfs-ha/values-production.yaml \
  --set iamMasterKey.existingSecret=rustfs-iam-master-key
```

## Rotating the key

The key file holds one key per line. The first line is the current key, any further lines are previous keys. The
wrapper exports the first as `RUSTFS_IAM_MASTER_KEY` and the rest as `RUSTFS_IAM_MASTER_KEY_OLD_KEYS`. Every key
must be at least 32 characters.

1. Put the new key on a new first line and keep the old key below it: `printf '%s\n%s\n' "$(openssl rand -hex 32)" "$(cat .iam-master-key)" > new && mv new .iam-master-key`.
2. Restart all nodes (compose: `up -d --force-recreate`; Helm: update the Secret and restart the pods). Records
   written under the old key are read with it and rewritten under the new key when they are read.
3. Restart once more so every record is loaded (and so rewritten), then remove the old key line. A user you
   have not seen read since the rotation may still be under the old key, so check by restarting with only the new
   key on a copy of the data before you drop the old one for good.

A key that was lost or leaked is not undone by this: copies of the drives made while the old key was current
stay readable with it.

## Upgrade note: deployments that already have IAM users

1. Back up the data and generate the key. Store the key before you use it.
2. Roll out the key to every node in one change (all compose services, or one `helm upgrade`). A mix of nodes with
   and without the key works for reading, but a node without the key writes new records in plain text.
3. Existing records are still plaintext on the drives. They are rewritten when read. To force it, restart the nodes
   once and list the users (`mc admin user ls`), or just wait: the server loads all users at startup.
4. Check with a user whose secret you know: search the data drives for it (`grep -rlaF` on the mounted volumes).
   Small records can be split across drives by erasure coding, so search for a long run of one repeated
   character in a test user's secret rather than for a normal secret.
5. Old copies are not scrubbed. Earlier versions of a record, snapshots and backups taken before the key was set
   still hold the plain text. If those left your control, rotate the affected users' secret keys.
6. Never remove the key afterwards without first rewriting the records. Without it the users disappear for the
   server until the key returns.

## Test evidence

Four-node distributed stack, 1.0.7, test user with a 40 character repeated secret:

| Step | Plain secret found on the data volumes |
|------|----------------------------------------|
| Stock stack, no key | 1 file |
| Same data, key enabled, nodes restarted | 0 files (record rewritten encrypted) |
| New user created with the key set | 0 files |
| All nodes restarted, user logs in | works |
| Restart with a different key | compose test with only a user record: starts and reports ready, the user is "not found". Kubernetes test with a policy document too: no pod becomes Ready (503) |
| Restart with no key | the wrapper refuses to start (container exits with a clear message) |
| Restart with the original key | user works again |
| Empty or short key file | container exits with a clear message |
| Rotation: file with new key, then old key | works; after one restart with the new key only, the user still works (records were rewritten); with the old key only, the user is gone |

Read-only replica stack with 1.0.4 nodes (and with a 1.0.7 writer): user creation, no plain secret on the shared
volume, reads through the replicas work, also after a restart.
