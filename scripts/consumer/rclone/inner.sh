#!/bin/sh
# Runs inside the rclone container (busybox sh). Called by rclone-test.sh.
#
# Remotes (from the environment, credentials from files):
#   app:  the application bucket as the restricted user (S3_ENDPOINT, S3_BUCKET, /creds/app.env)
#   bkp:  a second S3 bucket used as the backup target (BKP_ENDPOINT, BKP_BUCKET, /creds/bkp.env); with BKP_SUFFIX set
#         the backup can be another prefix of the same bucket (BKP_SAME_ENDPOINT=1 when it is the same TLS endpoint)
# MODE: base (default policy) or multipart (policy with the three multipart actions).
# Every key lives under nt-ci-rclone-<id>/. Prints PASS or FAIL lines and a final RESULT line.
set -u

MODE=${MODE:-base}
ID=$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')
P="nt-ci-rclone-$ID"
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "PASS $MODE/$1${2:+ :: $2}"; }
bad() { fail=$((fail + 1)); echo "FAIL $MODE/$1${2:+ :: $2}"; }
check() { # check <id> <detail> <command...>
    id=$1; detail=$2; shift 2
    if "$@" > /tmp/out.txt 2>&1; then ok "$id" "$detail"; else bad "$id" "$detail: $(tail -n 2 /tmp/out.txt | tr '\n' ' ' | cut -c1-200)"; fi
}

# shellcheck disable=SC1091
. /creds/app.env
export RCLONE_CONFIG_APP_TYPE=s3 RCLONE_CONFIG_APP_PROVIDER=Other RCLONE_CONFIG_APP_ENDPOINT="$S3_ENDPOINT"
export RCLONE_CONFIG_APP_ACCESS_KEY_ID="$S3_ACCESS_KEY" RCLONE_CONFIG_APP_SECRET_ACCESS_KEY="$S3_SECRET_KEY"
export RCLONE_CONFIG_APP_FORCE_PATH_STYLE=true RCLONE_CONFIG_APP_NO_CHECK_BUCKET=true
# shellcheck disable=SC1091
. /creds/bkp.env
export RCLONE_CONFIG_BKP_TYPE=s3 RCLONE_CONFIG_BKP_PROVIDER=Other RCLONE_CONFIG_BKP_ENDPOINT="$BKP_ENDPOINT"
export RCLONE_CONFIG_BKP_ACCESS_KEY_ID="$S3_ACCESS_KEY" RCLONE_CONFIG_BKP_SECRET_ACCESS_KEY="$S3_SECRET_KEY"
export RCLONE_CONFIG_BKP_FORCE_PATH_STYLE=true RCLONE_CONFIG_BKP_NO_CHECK_BUCKET=true
# rclone has no per-remote CA option for s3: the CA is the global --ca-cert (RCLONE_CA_CERT), which replaces the
# system roots. Trust the system roots plus the private CA so a backup target with a public certificate still works.
if [ -n "${S3_CA_FILE:-}" ]; then
    cat /etc/ssl/certs/ca-certificates.crt "$S3_CA_FILE" > /tmp/ca-bundle.pem 2> /dev/null || cp "$S3_CA_FILE" /tmp/ca-bundle.pem
    export RCLONE_CA_CERT=/tmp/ca-bundle.pem
fi
export RCLONE_CONFIG=/dev/null
A="app:$S3_BUCKET/$P"
B="bkp:$BKP_BUCKET/$P${BKP_SUFFIX:-}"

# source files: 0 B, 1 B, 100 KB, 5 MiB, 10 MiB (random), plus a name with a space and a non-ASCII name
mkdir -p /tmp/src /tmp/back
: > /tmp/src/zero.bin
head -c 1 /dev/urandom > /tmp/src/one.bin
head -c 102400 /dev/urandom > /tmp/src/small.bin
head -c 5242880 /dev/urandom > /tmp/src/five.bin
head -c 10485760 /dev/urandom > /tmp/src/ten.bin
head -c 3000 /dev/urandom > "/tmp/src/with space.bin"
head -c 3000 /dev/urandom > "/tmp/src/acao-ção.bin"
(cd /tmp/src && sha256sum -- * | sort -k2) > /tmp/src.sha

# 1. copy in as the restricted user, with the metadata key tipo; single PUT expected
if rclone copy /tmp/src "$A" -M --metadata-set tipo=documento --dump headers --log-file /tmp/dump.txt > /tmp/out.txt 2>&1; then ok copy-in "7 files up to 10 MiB"; else bad copy-in "$(tail -n 2 /tmp/out.txt | tr '\n' ' ')"; fi
mp=$(grep -c -E '(POST|PUT) .*(uploads|uploadId)' /tmp/dump.txt || true)
if [ "$mp" -eq 0 ]; then ok no-multipart-used "no CreateMultipartUpload or UploadPart in the request dump at the default cutoff"; else bad no-multipart-used "$mp multipart requests"; fi

# 2. metadata and content type on the server
rclone lsjson -M --files-only "$A" > /tmp/ls.json 2>/tmp/err.txt || bad lsjson "$(cat /tmp/err.txt)"
n=$(grep -c '"tipo":"documento"' /tmp/ls.json || true)
if [ "$n" -eq 7 ]; then ok metadata-tipo-on-server "7 of 7 objects carry tipo=documento"; else bad metadata-tipo-on-server "$n of 7"; fi

# 3. copy out to the backup remote with metadata, then compare with a download check
check copy-out "app -> bkp" rclone copy "$A" "$B" -M
check check-download-after-copy-out "rclone check --download, 0 differences" rclone check "$A" "$B" --download
check check-hash "rclone check (hash or size, whichever the remotes offer)" rclone check "$A" "$B"
rclone lsjson -M --files-only "$B" > /tmp/lsb.json 2>/dev/null
n=$(grep -c '"tipo":"documento"' /tmp/lsb.json || true)
if [ "$n" -eq 7 ]; then ok metadata-tipo-on-backup "7 of 7"; else bad metadata-tipo-on-backup "$n of 7"; fi

# 4. delete from the application bucket, copy back with metadata, compare again
check delete-all "restricted user deletes the prefix" rclone delete "$A"
left=$(rclone lsf "$A" 2>/dev/null | wc -l)
if [ "$left" -eq 0 ]; then ok delete-verified "0 objects left"; else bad delete-verified "$left left"; fi
check copy-back "bkp -> app with metadata" rclone copy "$B" "$A" -M
check check-download-after-copy-back "rclone check --download, 0 differences" rclone check "$A" "$B" --download
rclone lsjson -M --files-only "$A" > /tmp/ls2.json 2>/dev/null
n=$(grep -c '"tipo":"documento"' /tmp/ls2.json || true)
if [ "$n" -eq 7 ]; then ok metadata-tipo-after-restore "7 of 7"; else bad metadata-tipo-after-restore "$n of 7"; fi
rclone copy "$A" /tmp/back > /dev/null 2>&1
(cd /tmp/back && sha256sum -- * | sort -k2) > /tmp/back.sha
if cmp -s /tmp/src.sha /tmp/back.sha; then ok sha256-of-every-file "source and restored files identical"; else bad sha256-of-every-file "differs"; fi

# 5. a copy to a local directory keeps content but not tipo
rclone lsjson -M --files-only /tmp/back > /tmp/lsl.json 2>/dev/null
n=$(grep -c '"tipo"' /tmp/lsl.json || true)
echo "INFO local-directory-target :: objects with tipo after copying to a local directory: $n of 7"

# 6. forced multipart (cutoff 5 MiB, chunk 5 MiB): needs only s3:PutObject for the upload itself
rclone delete "$A" > /dev/null 2>&1
if rclone copy /tmp/src/ten.bin "$A" -M --metadata-set tipo=documento --s3-upload-cutoff 5M --s3-chunk-size 5M --dump headers --log-file /tmp/dump2.txt > /tmp/out.txt 2>&1; then ok forced-multipart-upload "10 MiB in 2 parts as the restricted user"; else bad forced-multipart-upload "$(tail -n 2 /tmp/out.txt | tr '\n' ' ' | cut -c1-200)"; fi
mp=$(grep -c -E 'POST .*uploads' /tmp/dump2.txt || true)
echo "INFO forced-multipart-requests :: CreateMultipartUpload requests seen: $mp"
check forced-multipart-content "download check against the source" rclone check /tmp/src "$A" --download --include ten.bin --one-way

# 7. multipart management calls: only allowed with the three extra actions
rclone backend list-multipart-uploads "$A" > /tmp/out.txt 2>&1; rc=$?
if [ "$MODE" = multipart ]; then
    if [ $rc -eq 0 ]; then ok list-multipart-uploads-allowed "with s3:ListBucketMultipartUploads"; else bad list-multipart-uploads-allowed "rc=$rc $(tail -n 1 /tmp/out.txt | cut -c1-160)"; fi
else
    if [ $rc -ne 0 ]; then ok list-multipart-uploads-denied "without the extra actions: $(tail -n 1 /tmp/out.txt | cut -c1-120)"; else bad list-multipart-uploads-denied "was allowed"; fi
fi

# cleanup: only keys under our own prefix, on both sides
rclone delete "$A" > /dev/null 2>&1
rclone delete "$B" > /dev/null 2>&1
echo "RESULT $([ "$fail" -eq 0 ] && echo PASS || echo FAIL) pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
