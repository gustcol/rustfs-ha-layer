#!/usr/bin/env bash
# Hash manifests kept in the backup repository, so verification and restore do not depend on
# ETags. Needs lib/common.sh and lib/repo.sh. Callers set: LOG_DIR (host), CLOGS (same dir seen
# from the tool container), COMMON_FLAGS (array of rclone flags).
# shellcheck shell=bash disable=SC2034
#
# Per bucket B and run R the repository holds, next to the key list:
#   B.md5sum     "md5  key" for every object that has a usable MD5 (single-part uploads)
#   B.sha256sum  "sha256  key" for every object without one (multipart ETag), read by download
#   B.meta       "size|modtime|key" for the sha256 entries, used to skip re-reading unchanged ones
# Hashes come from the SOURCE at backup time. Checking the copy against them needs no trust in
# the copy's own ETags.

# build_manifest BUCKET SRC_REMOTE CUR_REMOTE PREV_RUN_OR_EMPTY
# Writes $LOG_DIR/B.{lst,md5sum,sha256sum,meta,nohash,md5keys}. Keys that exist only on one side are skipped.
build_manifest() {
  local b="$1" src="$2" cur="$3" prev="$4" n
  rclone_run lsf "$src" -R --files-only --format hstp --separator "|" --hash md5 "${COMMON_FLAGS[@]}" > "$LOG_DIR/$b.srclist"
  rclone_run lsf "$cur" -R --files-only "${COMMON_FLAGS[@]}" > "$LOG_DIR/$b.lst"
  awk -F'|' -v OFS='' -v md5="$LOG_DIR/$b.md5sum" -v nh="$LOG_DIR/$b.nohash" -v mt="$LOG_DIR/$b.meta" -v mk="$LOG_DIR/$b.md5keys" '
    NR == FNR { d[$0] = 1; next }
    {
      p = substr($0, length($1) + length($2) + length($3) + 4)
      if (!(p in d)) next
      if ($1 == "") { print p > nh; print $2 "|" $3 "|" p > mt }
      else { print $1 "  " p > md5; print p > mk }
    }' "$LOG_DIR/$b.lst" "$LOG_DIR/$b.srclist"
  touch "$LOG_DIR/$b.md5sum" "$LOG_DIR/$b.nohash" "$LOG_DIR/$b.meta" "$LOG_DIR/$b.md5keys"
  # sha256 for objects without a usable hash: reuse the previous run's value when size and mtime match.
  : > "$LOG_DIR/$b.sha256sum"
  cp "$LOG_DIR/$b.nohash" "$LOG_DIR/$b.need"
  if [ -n "$prev" ] && [ -s "$LOG_DIR/$b.meta" ]; then
    rm -f "$LOG_DIR/$b.prev.meta" "$LOG_DIR/$b.prev.sha256sum"
    rclone_run copyto "$(repo_inventory dst "$prev" "$b" meta)" "$CLOGS/$b.prev.meta" -q >/dev/null 2>&1 || true
    rclone_run copyto "$(repo_inventory dst "$prev" "$b" sha256sum)" "$CLOGS/$b.prev.sha256sum" -q >/dev/null 2>&1 || true
    if [ -s "$LOG_DIR/$b.prev.meta" ] && [ -s "$LOG_DIR/$b.prev.sha256sum" ]; then
      : > "$LOG_DIR/$b.need"
      awk -v need="$LOG_DIR/$b.need" -v out="$LOG_DIR/$b.sha256sum" '
        FILENAME == ARGV[1] { pm[$0] = 1; next }
        FILENAME == ARGV[2] { ps[substr($0, 67)] = substr($0, 1, 64); next }
        { split($0, f, "|"); key = substr($0, length(f[1]) + length(f[2]) + 3)
          if (($0 in pm) && (key in ps)) print ps[key] "  " key > out; else print key > need }
        ' "$LOG_DIR/$b.prev.meta" "$LOG_DIR/$b.prev.sha256sum" "$LOG_DIR/$b.meta"
    fi
  fi
  if [ -s "$LOG_DIR/$b.need" ]; then
    n="$(grep -c '' "$LOG_DIR/$b.need" || true)"
    log "bucket $b: reading $n source object(s) without a usable hash to record SHA-256"
    rclone_run hashsum sha256 "$src" --download --files-from-raw "$CLOGS/$b.need" --transfers "$TRANSFERS" \
      >> "$LOG_DIR/$b.sha256sum" 2>"$LOG_DIR/$b.hashsum.err" || return 2
  fi
  sort -k2 "$LOG_DIR/$b.sha256sum" -o "$LOG_DIR/$b.sha256sum"
}

# Verification never fails open. The functions below set VERIFY_TOOL_ERROR=1 when rclone itself
# failed (unreachable remote, bad credentials, crash, a key that was not checked), and callers
# must treat that as "verification could not run" (exit code 5), not as a pass. Mismatches
# are written to the OUT_BAD file; a tool error also adds a line starting with "!" to it.
VERIFY_TOOL_ERROR=0

# compare_md5_listing REMOTE MD5SUM_FILE OUT_BAD : lists REMOTE with its MD5 (a plain listing, no
# object reads) and writes the keys whose MD5 differs from the manifest, or that are missing, to OUT_BAD.
compare_md5_listing() {
  local remote="$1" sums="$2" bad="$3" listing rc=0
  listing="$LOG_DIR/.dstmd5.$$"
  : > "$bad"
  rclone_run lsf "$remote" -R --files-only --format hp --separator "|" --hash md5 "${COMMON_FLAGS[@]}" > "$listing" 2> "$bad.err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    VERIFY_TOOL_ERROR=1
    echo "!rclone lsf failed with exit $rc, see $bad.err" >> "$bad"
    rm -f "$listing"
    return 0
  fi
  awk -F'|' -v bad="$bad" '
    FILENAME == ARGV[1] { have[substr($0, length($1) + 2)] = $1; next }
    { want = substr($0, 1, 32); key = substr($0, 35)
      if (!(key in have) || have[key] != want) print key >> bad }
    ' "$listing" "$sums"
  rm -f "$listing"
}

# _verify_hashsum ALGO DOWNLOAD(--download|"") REMOTE SUMFILE KEYSFILE OUT_BAD
# Checks the keys in KEYSFILE (a file in $LOG_DIR) against SUMFILE with rclone hashsum -C and requires:
# rclone exit 0, no line other than "= key", and exactly one "= key" per key in KEYSFILE.
# stdout and stderr of rclone are kept in OUT_BAD.out and OUT_BAD.err.
_verify_hashsum() {
  local algo="$1" dl="$2" remote="$3" sums="$4" keys="$5" bad="$6" rc=0 want got other
  : > "$bad"
  [ -s "$LOG_DIR/$keys" ] || return 0
  rclone_run hashsum "$algo" "$remote" ${dl:+"$dl"} --files-from-raw "$CLOGS/$keys" -C "$CLOGS/$sums" \
    --transfers "$TRANSFERS" > "$bad.out" 2> "$bad.err" || rc=$?
  # Every line that is not "= key" is a problem: "*" differs, "-" or "+" missing on one side, "!" error.
  sed -n 's/^[*+!-] //p' "$bad.out" > "$bad"
  want="$(grep -c '' "$LOG_DIR/$keys" || true)"
  got="$(grep -c '^= ' "$bad.out" || true)"
  other="$(grep -vc '^= ' "$bad.out" || true)"
  if [ "$rc" -ne 0 ] && grep -Eiq 'operation error|dial tcp|connection refused|no such host|exceeded maximum|AccessDenied|InvalidAccessKeyId|SignatureDoesNotMatch|Forbidden|context deadline|i/o timeout' "$bad.err"; then
    # the remote could not be read (unreachable, refused, bad credentials): not a statement about the data
    VERIFY_TOOL_ERROR=1
    echo "!rclone hashsum $algo could not read the remote (exit $rc), see $bad.err" >> "$bad"
  elif [ "$rc" -ne 0 ] && [ "$other" -eq 0 ]; then
    # rclone failed without naming a bad key: unreachable remote, authentication, crash
    VERIFY_TOOL_ERROR=1
    echo "!rclone hashsum $algo failed with exit $rc and no per-key result, see $bad.err" >> "$bad"
  elif [ "$got" -ne "$want" ] && [ ! -s "$bad" ]; then
    # exit 0 but not every key was confirmed
    VERIFY_TOOL_ERROR=1
    echo "!only $got of $want keys were confirmed, see $bad.out" >> "$bad"
  fi
}

# verify_sha256 REMOTE SUMFILE KEYSFILE OUT_BAD : download the listed keys and compare SHA-256.
verify_sha256() { _verify_hashsum sha256 --download "$1" "$2" "$3" "$4"; }

# verify_md5_download REMOTE SUMFILE KEYSFILE OUT_BAD : same for MD5 by download (full verification).
verify_md5_download() { _verify_hashsum md5 --download "$1" "$2" "$3" "$4"; }
