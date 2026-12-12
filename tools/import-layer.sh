#!/usr/bin/env bash
# Import the layer files from the working branches into this repository.
#
#   tools/import-layer.sh --repo DIR --reports-dir DIR --policy FILE [options]
#
# Options:
#   --repo DIR          git repository (or any of its worktrees) that holds the source branches
#                       (default: $RUSTFS_HA_SOURCE_REPO)
#   --reports-dir DIR   directory with the harness and reports (default: $RUSTFS_HA_REPORTS_DIR)
#   --policy FILE       local publication policy, see tools/policy.tsv (default: $RUSTFS_HA_POLICY)
#   --only NAME[,NAME]  import only these sources; the others keep their files and lock entries
#   --skip NAME[,NAME]  import every source except these; skipped ones keep their files and lock entries
#   --ref NAME=REF      take source NAME from REF instead of the ref in sources.tsv (repeatable)
#   --dry-run           do everything except writing into the repository
#
# For every source in tools/import/sources.tsv it exports, at one commit and never from a
# working tree, the files the source added or changed, places them as tools/import/mapping.tsv
# says, applies tools/import/rewrites.tsv, refuses denied paths and content, runs
# tools/check-private.sh on the result, and then replaces the previous import. What was imported
# from which commit is recorded in tools/import/import.lock. Running it twice in a row on the
# same commits changes nothing.
#
# Paths are untrusted. Source paths, destinations and lock rows that are absolute, contain a ".."
# or "." segment, an empty segment, a tab, a newline or a carriage return are refused, as are
# symlinks and submodules; the source commit must pass git fsck; and every write or delete is
# checked to land inside this repository. A destination that exists but was not written by an
# earlier import belongs to this repository and is never overwritten.
#
# Exit status: 0 imported (or dry run passed), 1 a check failed, 2 usage or setup error.
set -euo pipefail

if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
  echo "import-layer: needs bash 4 or newer" >&2
  exit 2
fi

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${here}/.." && pwd)"
cfg="${here}/import"
lock="${cfg}/import.lock"

src_repo="${RUSTFS_HA_SOURCE_REPO:-}"
reports_dir="${RUSTFS_HA_REPORTS_DIR:-}"
policy="${RUSTFS_HA_POLICY:-}"
only=""
skip=""
dry_run=0
declare -A ref_override=()

usage() { sed -n '2,24p' "$0"; }
die() { echo "import-layer: $*" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) src_repo="${2:?}"; shift 2 ;;
    --reports-dir) reports_dir="${2:?}"; shift 2 ;;
    --policy) policy="${2:?}"; shift 2 ;;
    --only) only="${2:?}"; shift 2 ;;
    --skip) skip="${2:?}"; shift 2 ;;
    --ref)
      [[ "${2:-}" == *=* ]] || die "--ref needs NAME=REF"
      ref_override["${2%%=*}"]="${2#*=}"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

[[ -n "${policy}" ]] || die "a local policy file is required (--policy or RUSTFS_HA_POLICY)"
[[ -r "${policy}" ]] || die "cannot read policy file ${policy}"

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# Read a TSV file without comments and blank lines.
rows() { grep -v -E '^[[:space:]]*(#|$)' "$1" || true; }

selected() {
  if [[ -n "${skip}" && ",${skip}," == *",$1,"* ]]; then return 1; fi
  [[ -z "${only}" ]] && return 0
  [[ ",${only}," == *",$1,"* ]]
}

# ---------------------------------------------------------------- policy: deny globs
deny_globs=()
while IFS=$'\t' read -r kind glob _; do
  [[ "${kind}" == deny ]] && deny_globs+=("${glob}")
done < <(rows "${here}/policy.tsv"; rows "${policy}")

denied() {
  local p="$1" g base
  base="${p##*/}"
  for g in "${deny_globs[@]}"; do
    # shellcheck disable=SC2053  # the glob is meant to match as a pattern
    if [[ "${p}" == ${g} || "${base}" == ${g} ]]; then
      echo "${g}"; return 0
    fi
  done
  # .env files with values. Only *.example files may be imported, and they are checked below.
  if [[ "${base}" == .env || "${base}" == .env.* || "${base}" == *.env ]] && [[ "${base}" != *.example ]]; then
    echo ".env file"; return 0
  fi
  return 1
}

# ---------------------------------------------------------------- path safety
# safe_rel PATH: a relative path with no "", "." or ".." segment and no control characters.
safe_rel() {
  local p="$1" seg
  [[ -n "${p}" && "${p}" != /* && "${p}" != */ ]] || return 1
  [[ "${p}" != *$'\t'* && "${p}" != *$'\n'* && "${p}" != *$'\r'* && "${p}" != *\\* ]] || return 1
  local -a segs
  IFS=/ read -r -a segs <<<"${p}"
  for seg in "${segs[@]}"; do
    [[ -n "${seg}" && "${seg}" != . && "${seg}" != .. ]] || return 1
  done
}

repo_phys="$(cd -P "${repo_root}" && pwd)"
# inside_repo DEST: the physical location of DEST is inside the repository and DEST is not a
# symlink, so a write or delete cannot be redirected elsewhere.
inside_repo() {
  local dest="$1" dir
  safe_rel "${dest}" || return 1
  [[ ! -L "${repo_root}/${dest}" ]] || return 1
  dir="$(dirname "${repo_root}/${dest}")"
  while [[ ! -d "${dir}" ]]; do
    [[ ! -L "${dir}" ]] || return 1
    dir="$(dirname "${dir}")"
  done
  dir="$(cd -P "${dir}" && pwd)" || return 1
  [[ "${dir}" == "${repo_phys}" || "${dir}" == "${repo_phys}/"* ]]
}

# ---------------------------------------------------------------- mapping lookup
declare -a map_src=() map_mode=() map_dst=() map_name=()
while IFS=$'\t' read -r name mode src dst _; do
  map_name+=("${name}"); map_mode+=("${mode}"); map_src+=("${src}"); map_dst+=("${dst}")
done < <(rows "${cfg}/mapping.tsv")

# lookup NAME MODE PATH -> prints destination, "-" for an explicit skip, nothing when unmapped
lookup() {
  local name="$1" mode="$2" path="$3" i best=-1 best_len=-1 s
  for i in "${!map_src[@]}"; do
    [[ "${map_name[$i]}" == "${name}" && "${map_mode[$i]}" == "${mode}" ]] || continue
    s="${map_src[$i]}"
    if [[ "${s}" == */ ]]; then
      [[ "${path}" == "${s}"* ]] || continue
    else
      [[ "${path}" == "${s}" ]] || continue
    fi
    if (( ${#s} > best_len )); then best=$i; best_len=${#s}; fi
  done
  (( best >= 0 )) || return 0
  s="${map_src[$best]}"
  if [[ "${map_dst[$best]}" == "-" ]]; then echo "-"
  elif [[ "${s}" == */ ]]; then echo "${map_dst[$best]}${path#"${s}"}"
  else echo "${map_dst[$best]}"; fi
}

# ---------------------------------------------------------------- staging
work="$(mktemp -d "${TMPDIR:-/tmp}/import-layer.XXXXXX")"
trap 'rm -rf "${work}"' EXIT
stage="${work}/stage"
mkdir -p "${stage}"
: >"${work}/new.lock"
: >"${work}/notes"
: >"${work}/refused"
declare -A owner=()        # destination -> source name
declare -A processed=()    # source names whose files were exported in this run

note() { printf '%s\n' "$*" >>"${work}/notes"; }
refuse() { printf '%s\t%s\n' "$1" "$2" >>"${work}/refused"; }

# Destinations written by the previous import. Anything else that exists is owned by this repository.
declare -A old_dest=()

place() { # place NAME DEST SRCPATH ORIGIN (file content is on stdin)
  local name="$1" dest="$2" srcpath="$3" origin="$4" why
  if ! safe_rel "${srcpath}"; then
    refuse "${name}:$(printf '%q' "${srcpath}")" "unsafe source path"; cat >/dev/null; return 0
  fi
  if ! safe_rel "${dest}"; then
    refuse "${name}:${srcpath}" "unsafe destination $(printf '%q' "${dest}")"; cat >/dev/null; return 0
  fi
  if [[ -z "${old_dest[${dest}]:-}" && ( -e "${repo_root}/${dest}" || -L "${repo_root}/${dest}" ) ]]; then
    refuse "${dest}" "exists and is owned by this repository, not by an import (from ${name}:${srcpath})"
    cat >/dev/null; return 0
  fi
  if [[ -n "${owner[${dest}]:-}" ]]; then
    printf '%s\t%s\n' "${dest}" "written by both ${owner[${dest}]} and ${name}" >>"${work}/refused"
    cat >/dev/null; return 0
  fi
  if why="$(denied "${srcpath}")" || why="$(denied "${dest}")"; then
    printf '%s\t%s\n' "${name}:${srcpath}" "denied (${why})" >>"${work}/refused"
    cat >/dev/null; return 0
  fi
  owner["${dest}"]="${name}"
  mkdir -p "$(dirname "${stage}/${dest}")"
  cat >"${stage}/${dest}"
  printf 'file\t%s\t%s\t%s\t%s\n' "${dest}" "${name}" "${srcpath}" "${origin}" >>"${work}/new.lock"
}

: >"${work}/empty.lock"
old_lock="${lock}"
[[ -f "${old_lock}" ]] || old_lock="${work}/empty.lock"
while IFS=$'\t' read -r kind a _; do
  [[ "${kind}" == file ]] && old_dest["${a}"]=1
done < <(rows "${old_lock}")

# export_blob NAME COMMIT MODE PATH DEST: place one blob, refusing anything but regular files.
export_blob() {
  local name="$1" commit="$2" mode_bits="$3" path="$4" dest="$5"
  case "${mode_bits}" in
    100644|100755) ;;
    120000) refuse "${name}:${path}" "symlink in the source tree"; return 0 ;;
    160000) refuse "${name}:${path}" "submodule in the source tree"; return 0 ;;
    *) refuse "${name}:${path}" "unexpected tree entry mode ${mode_bits}"; return 0 ;;
  esac
  # Not a pipeline: place must run in this shell so the owner map keeps its entries.
  git -C "${src_repo}" cat-file blob "${commit}:${path}" >"${work}/blob"
  place "${name}" "${dest}" "${path}" "${commit}" <"${work}/blob"
  [[ "${mode_bits}" == 100755 && -f "${stage}/${dest}" ]] && chmod 0755 "${stage}/${dest}"
  return 0
}

import_git() {
  local name="$1" ref="$2" base="$3" commit mb path status dest mode_bits n=0
  [[ -n "${src_repo}" ]] || die "source ${name} needs --repo"
  if ! commit="$(git -C "${src_repo}" rev-parse --verify -q "${ref}^{commit}")"; then
    note "MISSING ${name}: ref ${ref} not found; previous files kept"
    return 1
  fi
  mb="$(git -C "${src_repo}" merge-base "${base}" "${commit}")" || die "no merge base for ${name} (${base}, ${ref})"
  if [[ "${mb}" == "${commit}" ]]; then
    note "EMPTY ${name}: ${ref} (${commit:0:12}) has no commits beyond ${base}; nothing to import"
    printf 'source\t%s\t%s\t%s\n' "${name}" "${commit}" "${mb}" >>"${work}/new.lock"
    return 0
  fi
  printf 'source\t%s\t%s\t%s\n' "${name}" "${commit}" "${mb}" >>"${work}/new.lock"
  if ! git -C "${src_repo}" fsck --no-progress --no-dangling --strict "${commit}" >"${work}/fsck" 2>&1; then
    refuse "${name}" "git fsck failed on ${commit:0:12}: $(head -n 3 "${work}/fsck" | tr '\n' ' ')"
    return 0
  fi

  # Files added or changed by the layer (deletions are upstream removals and are ignored).
  while IFS= read -r -d '' status && IFS= read -r -d '' path; do
    case "${status}" in A|M|T) ;; *) continue ;; esac
    if ! safe_rel "${path}"; then refuse "${name}:$(printf '%q' "${path}")" "unsafe source path"; continue; fi
    dest="$(lookup "${name}" changed "${path}")"
    if [[ -z "${dest}" ]]; then note "UNMAPPED ${name}: ${path}"; continue; fi
    [[ "${dest}" == "-" ]] && continue
    mode_bits="$(git -C "${src_repo}" ls-tree --full-tree "${commit}" -- "${path}" | cut -d' ' -f1)"
    export_blob "${name}" "${commit}" "${mode_bits}" "${path}" "${dest}"
    n=$((n + 1))
  done < <(git -C "${src_repo}" diff --name-status --no-renames -z "${mb}" "${commit}")

  # Whole-tree exports.
  local i prefix
  for i in "${!map_src[@]}"; do
    [[ "${map_name[$i]}" == "${name}" && "${map_mode[$i]}" == tree && "${map_src[$i]}" == */ ]] || continue
    prefix="${map_src[$i]}"
    while IFS= read -r -d '' entry; do
      mode_bits="${entry%% *}"
      path="${entry#*$'\t'}"
      if ! safe_rel "${path}"; then refuse "${name}:$(printf '%q' "${path}")" "unsafe source path"; continue; fi
      dest="$(lookup "${name}" tree "${path}")"
      [[ -z "${dest}" || "${dest}" == "-" ]] && continue
      export_blob "${name}" "${commit}" "${mode_bits}" "${path}" "${dest}"
      n=$((n + 1))
    done < <(git -C "${src_repo}" ls-tree -r -z --full-tree "${commit}" -- "${prefix}")
  done
  note "OK ${name}: ${ref} at ${commit:0:12} (base ${mb:0:12}), ${n} file(s) exported"
}

import_dir() {
  local name="$1" ref="$2" root path rel dest n=0 sums
  [[ -n "${reports_dir}" ]] || die "source ${name} needs --reports-dir"
  root="${reports_dir}/${ref}"
  if [[ ! -e "${root}" ]]; then
    note "MISSING ${name}: ${ref} does not exist in the reports directory"
    return 1
  fi
  sums="${work}/${name}.sums"
  : >"${sums}"
  if [[ -L "${root}" ]] || { [[ -d "${root}" ]] && [[ -n "$(find "${root%/}" -type l -print -quit)" ]]; }; then
    refuse "${name}:${ref}" "contains a symlink"
    return 0
  fi
  if [[ -f "${root}" ]]; then
    dest="$(lookup "${name}" dir "${ref}")"
    if [[ -n "${dest}" && "${dest}" != "-" ]]; then
      place "${name}" "${dest}" "${ref}" "dir" <"${root}"
      printf '%s  %s\n' "$(sha256 "${root}")" "${ref}" >>"${sums}"
      n=1
    fi
  else
    while IFS= read -r -d '' path; do
      rel="${ref%/}/${path#"${root%/}/"}"
      if ! safe_rel "${rel}"; then refuse "${name}:$(printf '%q' "${rel}")" "unsafe source path"; continue; fi
      dest="$(lookup "${name}" dir "${rel}")"
      if [[ -z "${dest}" ]]; then note "UNMAPPED ${name}: ${rel}"; continue; fi
      [[ "${dest}" == "-" ]] && continue
      place "${name}" "${dest}" "${rel}" "dir" <"${path}"
      [[ -x "${path}" && -f "${stage}/${dest}" ]] && chmod 0755 "${stage}/${dest}"
      printf '%s  %s\n' "$(sha256 "${path}")" "${rel}" >>"${sums}"
      n=$((n + 1))
    done < <(find "${root%/}" -type f -print0 | LC_ALL=C sort -z)
  fi
  if [[ "${n}" -eq 0 ]]; then
    note "EMPTY ${name}: ${ref} has no files"
  else
    note "OK ${name}: ${ref}, ${n} file(s), not version controlled (content hash recorded)"
  fi
  printf 'source\t%s\tcontent:%s\t-\n' "${name}" "$(sha256 "${sums}")" >>"${work}/new.lock"
}

while IFS=$'\t' read -r name type ref base; do
  if ! selected "${name}"; then note "SKIPPED ${name}: not selected in this run; previous files kept"; continue; fi
  ref="${ref_override[${name}]:-${ref}}"
  case "${type}" in
    git) if import_git "${name}" "${ref}" "${base}"; then processed["${name}"]=1; fi ;;
    dir) if import_dir "${name}" "${ref}"; then processed["${name}"]=1; fi ;;
    *) die "unknown source type ${type} for ${name}" ;;
  esac
done < <(rows "${cfg}/sources.tsv")

# Sources not processed in this run (not selected, or missing) keep their previous files.
while IFS=$'\t' read -r kind a b c d; do
  case "${kind}" in
    source) [[ -n "${processed[${a}]:-}" ]] || printf 'source\t%s\t%s\t%s\n' "${a}" "${b}" "${c}" >>"${work}/new.lock" ;;
    file)
      if ! safe_rel "${a}"; then refuse "import.lock" "unsafe destination in a lock row: $(printf '%q' "${a}")"; continue; fi
      [[ -n "${processed[${b}]:-}" ]] && continue
      if ! inside_repo "${a}"; then refuse "${a}" "lock row resolves outside the repository or to a symlink"; continue; fi
      if [[ -f "${repo_root}/${a}" ]]; then
        owner["${a}"]="${b}"
        mkdir -p "$(dirname "${stage}/${a}")"
        cp -p "${repo_root}/${a}" "${stage}/${a}"
        # The kept file was rewritten when it was imported; mark it so it is not rewritten again.
        printf '%s\n' "${a}" >>"${work}/kept"
        printf 'file\t%s\t%s\t%s\t%s\n' "${a}" "${b}" "${c}" "${d%%$'\t'*}" >>"${work}/new.lock"
      fi ;;
  esac
done < <(rows "${old_lock}")

# ---------------------------------------------------------------- rewrites
: >>"${work}/kept"
(cd "${stage}" && find . -type f | sed 's#^\./##' | LC_ALL=C sort) >"${work}/files"
grep -v -x -F -f "${work}/kept" "${work}/files" >"${work}/rewrite-files" || true

STAGE="${stage}" perl -e '
use strict;
use warnings;
my ($rules_file, $list) = @ARGV;
my @rules;
open(my $rf, "<", $rules_file) or die "$rules_file: $!\n";
my $ln = 0;
while (my $l = <$rf>) {
  $ln++;
  chomp $l;
  next if $l =~ /^\s*(#|$)/;
  my ($glob, $kind, $from, $to) = split /\t/, $l, -1;
  $to = "" unless defined $to;
  die "rewrites.tsv line $ln: bad rule\n" unless defined $from && length $from;
  # In lit rules "\n" stands for a newline on both sides; in re rules only in <to>.
  $from =~ s/\\n/\n/g if $kind eq "lit";
  $to =~ s/\\n/\n/g;
  (my $gre = quotemeta $glob) =~ s/\\\*/.*/g;
  $gre =~ s/\\\?/./g;
  push @rules, { line => $ln, glob => qr/^$gre$/, kind => $kind, from => $from, to => $to, hits => 0 };
}
close $rf;
open(my $lf, "<", $list) or die;
my @files = map { chomp; $_ } <$lf>;
close $lf;
for my $f (@files) {
  my $p = "$ENV{STAGE}/$f";
  next unless -T $p;
  open(my $fh, "<", $p) or die "$p: $!\n";
  local $/;
  my $text = <$fh>;
  close $fh;
  my $orig = $text;
  for my $r (@rules) {
    next unless $f =~ $r->{glob};
    my $before = $text;
    if ($r->{kind} eq "lit") {
      my ($from, $to) = ($r->{from}, $r->{to});
      $text =~ s/\Q$from\E/$to/g;
    } elsif ($r->{kind} eq "re") {
      my $to = $r->{to};
      $text =~ s/$r->{from}/my @c = (undef, $1, $2, $3, $4, $5, $6, $7, $8, $9); (my $t = $to) =~ s{\$(\d)}{defined $c[$1] ? $c[$1] : ""}ge; $t/ge;
    } elsif ($r->{kind} eq "dropline") {
      my $re = $r->{from};
      $text = join("", grep { !/$re/ } split(/(?<=\n)/, $text));
    } elsif ($r->{kind} eq "dropsec") {
      my $h = quotemeta $r->{from};
      $text =~ s/^## $h[ \t]*\n.*?(?=^## |\z)//ms;
    } else {
      die "rewrites.tsv line $r->{line}: unknown kind $r->{kind}\n";
    }
    $r->{hits}++ if $text ne $before;
  }
  if ($text ne $orig) {
    open(my $out, ">", $p) or die "$p: $!\n";
    print $out $text;
    close $out;
    print "REWRITTEN $f\n";
  }
}
for my $r (@rules) {
  print "UNUSED rewrites.tsv line $r->{line} ($r->{kind} on $r->{from})\n" unless $r->{hits};
}
' "${cfg}/rewrites.tsv" "${work}/rewrite-files" >"${work}/rewrite-log"

# ---------------------------------------------------------------- content checks
while IFS= read -r f; do
  p="${stage}/${f}"
  [[ -f "${p}" ]] || continue
  if grep -q -E -e '-----BEGIN (CERTIFICATE|[A-Z ]*PRIVATE KEY)-----' "${p}" 2>/dev/null; then
    printf '%s\t%s\n' "${f}" "contains a certificate or private key block" >>"${work}/refused"
  fi
  if [[ "${f##*/}" == *.example ]]; then
    # Secret-looking variables in example env files must be empty.
    while IFS= read -r hit; do
      printf '%s\t%s\n' "${f}" "example file sets a secret value: ${hit%%=*}" >>"${work}/refused"
    # A name that ends in _GID, _UID, _FILE, _DIR or _PATH holds an id or a location, not the secret.
    done < <(grep -E '^[[:space:]]*(export[[:space:]]+)?[A-Za-z0-9_]*(SECRET|PASSWORD|PASSWD|TOKEN|ACCESS_KEY|PRIVATE)[A-Za-z0-9_]*=[^[:space:]#]' "${p}" |
      grep -v -E '^[[:space:]]*(export[[:space:]]+)?[A-Za-z0-9_]*_(GID|UID|FILE|DIR|PATH)=' || true)
  fi
done <"${work}/files"

# ---------------------------------------------------------------- report
LC_ALL=C sort -o "${work}/new.lock" "${work}/new.lock"

# Add the content hash of every placed file to the lock.
: >"${work}/final.lock"
while IFS=$'\t' read -r kind a b c d; do
  if [[ "${kind}" == file ]]; then
    printf 'file\t%s\t%s\t%s\t%s\t%s\n' "${a}" "${b}" "${c}" "${d}" "$(sha256 "${stage}/${a}")" >>"${work}/final.lock"
  else
    printf '%s\t%s\t%s\t%s\n' "${kind}" "${a}" "${b}" "${c}" >>"${work}/final.lock"
  fi
done <"${work}/new.lock"
{
  echo "# Written by tools/import-layer.sh. Do not edit by hand."
  echo "# source <name> <commit or content hash> <merge base>"
  echo "# file <destination> <source> <source path> <commit or dir> <sha256 of the imported file>"
  cat "${work}/final.lock"
} >"${work}/import.lock"

echo "== Sources"
LC_ALL=C sort "${work}/notes" | grep -v '^UNMAPPED' || true
if grep -q '^UNMAPPED' "${work}/notes"; then
  echo "== Changed files with no mapping (not imported)"
  grep '^UNMAPPED' "${work}/notes" | sed 's/^UNMAPPED /  /'
fi

echo "== Rewrites"
echo "  files rewritten: $(grep -c '^REWRITTEN' "${work}/rewrite-log" || true)"
grep '^UNUSED' "${work}/rewrite-log" | sed 's/^/  /' || true

echo "== Changes since the last import"
awk -F'\t' '$1=="source"{print $2"\t"$3}' "${old_lock}" | LC_ALL=C sort >"${work}/old.src"
awk -F'\t' '$1=="source"{print $2"\t"$3}' "${work}/import.lock" | LC_ALL=C sort >"${work}/new.src"
LC_ALL=C join -t $'\t' -a 1 -a 2 -e '(none)' -o 0,1.2,2.2 "${work}/old.src" "${work}/new.src" |
  awk -F'\t' '$2!=$3{printf "  source %s: %s -> %s\n", $1, substr($2,1,20), substr($3,1,20)}'
awk -F'\t' '$1=="file"{print $2"\t"$6}' "${old_lock}" | LC_ALL=C sort >"${work}/old.files"
while IFS=$'\t' read -r dest _; do
  inside_repo "${dest}" || refuse "${dest}" "lock row resolves outside the repository or to a symlink"
done <"${work}/old.files"
while IFS= read -r f; do
  inside_repo "${f}" || refuse "${f}" "destination resolves outside the repository or to a symlink"
done <"${work}/files"
awk -F'\t' '$1=="file"{print $2"\t"$6}' "${work}/import.lock" | LC_ALL=C sort >"${work}/new.files"
LC_ALL=C join -t $'\t' -a 1 -a 2 -e '-' -o 0,1.2,2.2 "${work}/old.files" "${work}/new.files" |
  awk -F'\t' '
    $2=="-" {print "  added    " $1; a++; next}
    $3=="-" {print "  removed  " $1; r++; next}
    $2!=$3  {print "  changed  " $1; c++; next}
    {u++}
    END {printf "  %d added, %d changed, %d removed, %d unchanged\n", a, c, r, u}'

failed=0
if [[ -s "${work}/refused" ]]; then
  echo "== Refused"
  sed 's/^/  /' "${work}/refused"
  failed=1
fi

echo "== Private details check"
if ! "${here}/check-private.sh" --root "${stage}" --policy "${policy}" --require-policy; then
  failed=1
fi

if [[ "${failed}" -ne 0 ]]; then
  echo "import-layer: FAILED, nothing was written" >&2
  exit 1
fi
if [[ "${dry_run}" -eq 1 ]]; then
  echo "import-layer: dry run passed, nothing was written"
  exit 0
fi

# ---------------------------------------------------------------- write
# Remove files of the previous import that are not part of this one.
# Every path was checked above; check again right before acting on it.
while IFS=$'\t' read -r dest _; do
  [[ -f "${stage}/${dest}" ]] && continue
  inside_repo "${dest}" || die "refusing to delete ${dest}"
  rm -f "${repo_root:?}/${dest}"
done <"${work}/old.files"
while IFS= read -r f; do
  inside_repo "${f}" || die "refusing to write ${f}"
  mkdir -p "$(dirname "${repo_root}/${f}")"
  cp -p "${stage}/${f}" "${repo_root}/${f}"
done <"${work}/files"
cp "${work}/import.lock" "${lock}"
echo "import-layer: done; review with git status and git diff"
