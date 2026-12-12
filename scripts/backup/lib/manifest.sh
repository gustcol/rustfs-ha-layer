#!/usr/bin/env bash
# Hash manifests kept in the backup repository, so verification and restore do not depend on
# ETags. Needs lib/common.sh and lib/repo.sh. Callers set: LOG_DIR (host), CLOGS (same dir seen
# from the tool container), COMMON_FLAGS (array of rclone flags).
# shellcheck shell=bash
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
    n="$(grep -c '' "$LOG_DIR/$b.need")"
    log "bucket $b: reading $n source object(s) without a usable hash to record SHA-256"
    rclone_run hashsum sha256 "$src" --download --files-from-raw "$CLOGS/$b.need" --transfers "$TRANSFERS" \
      >> "$LOG_DIR/$b.sha256sum" 2>"$LOG_DIR/$b.hashsum.err" || return 2
  fi
  sort -k2 "$LOG_DIR/$b.sha256sum" -o "$LOG_DIR/$b.sha256sum"
}

# compare_md5_listing REMOTE MD5SUM_FILE OUT_BAD : lists REMOTE with its MD5 (a plain listing, no
# object reads) and writes the keys whose MD5 differs from the manifest, or that are missing, to OUT_BAD.
compare_md5_listing() {
  local remote="$1" sums="$2" bad="$3" listing
  listing="$LOG_DIR/.dstmd5.$$"
  rclone_run lsf "$remote" -R --files-only --format hp --separator "|" --hash md5 "${COMMON_FLAGS[@]}" > "$listing"
  awk -F'|' -v bad="$bad" '
    FILENAME == ARGV[1] { have[substr($0, length($1) + 2)] = $1; next }
    { want = substr($0, 1, 32); key = substr($0, 35)
      if (!(key in have) || have[key] != want) print key > bad }
    ' "$listing" "$sums"
  touch "$bad"
  rm -f "$listing"
}

# verify_sha256 REMOTE SUMFILE KEYSFILE OUT_BAD : download the listed keys and compare SHA-256.
# SUMFILE and KEYSFILE live in $LOG_DIR. Keys that differ or are missing go to OUT_BAD.
verify_sha256() {
  local remote="$1" sums="$2" keys="$3" bad="$4"
  : > "$bad"
  [ -s "$LOG_DIR/$keys" ] || return 0
  rclone_run hashsum sha256 "$remote" --download --files-from-raw "$CLOGS/$keys" -C "$CLOGS/$sums" \
    --transfers "$TRANSFERS" 2>/dev/null | sed -n 's/^[*-] //p' > "$bad" || true
}

# verify_md5_download REMOTE SUMFILE KEYSFILE OUT_BAD : same for MD5 by download (full verification).
verify_md5_download() {
  local remote="$1" sums="$2" keys="$3" bad="$4"
  : > "$bad"
  [ -s "$LOG_DIR/$keys" ] || return 0
  rclone_run hashsum md5 "$remote" --download --files-from-raw "$CLOGS/$keys" -C "$CLOGS/$sums" \
    --transfers "$TRANSFERS" 2>/dev/null | sed -n 's/^[*-] //p' > "$bad" || true
}
