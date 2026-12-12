#!/usr/bin/env bash
# Check that no HAProxy cache rule can serve or store a request that carries credentials.
#
#   tools/check-cache-rules.sh               check every HAProxy config under deploy/
#   tools/check-cache-rules.sh FILE...       check these files
#   tools/check-cache-rules.sh --self-test   check that broken rules are caught
#
# A text-level check, run next to "haproxy -c". For every config that uses a cache:
#   - each "http-request cache-use" rule has an "if" condition, with no "unless" and no "||",
#     that includes !has_auth, !has_cookie, !has_token and !has_query;
#   - those ACLs are defined as presence tests of the Authorization, Cookie and
#     X-Amz-Security-Token headers and of a query string (presigned URLs carry X-Amz-Signature
#     in the query string);
#   - "http-response cache-store" appears only in a section that also has a guarded cache-use
#     (HAProxy stores only responses to requests that went through cache-use).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"

check_file() { # check_file FILE ; prints problems, returns 1 when there are any
  perl -ne '
    BEGIN { %need = (has_auth => qr/^req\.hdr\(authorization\)\s+-m\s+found$/i,
                     has_cookie => qr/^req\.hdr\(cookie\)\s+-m\s+found$/i,
                     has_token => qr/^req\.hdr\(x-amz-security-token\)\s+-m\s+found$/i,
                     has_query => qr/^query\s+-m\s+found$/i); $bad = 0; }
    sub section_end {
      if ($store && !$use) { print "$ARGV: section \"$sec\" stores in the cache without a cache-use rule\n"; $bad++; }
      for my $a (sort keys %need) {
        next unless $use;
        if (!defined $acl{$a}) { print "$ARGV: section \"$sec\" uses the cache but does not define acl $a\n"; $bad++; }
        elsif ($acl{$a} !~ $need{$a}) { print "$ARGV: acl $a is \"$acl{$a}\", not the expected presence test\n"; $bad++; }
      }
      %acl = (); $use = 0; $store = 0;
    }
    s/#.*//; s/^\s+|\s+$//g; next unless length;
    if (/^(global|defaults|frontend|backend|listen|cache|resolvers|userlist|peers)\b\s*(\S*)/) { section_end(); $sec = "$1 $2"; next; }
    if (/^acl\s+(\S+)\s+(.*)$/) { $acl{$1} = $2; next; }
    if (/^http-request\s+cache-use\b(.*)$/) {
      my $rest = $1; $use++;
      if ($rest !~ /\bif\b/ || $rest =~ /\bunless\b|\|\||\bor\b/) {
        print "$ARGV:$.: cache-use needs a plain \"if\" condition (no unless, no or): $_\n"; $bad++; next;
      }
      for my $a (sort keys %need) {
        unless ($rest =~ /!\s*$a\b/) { print "$ARGV:$.: cache-use does not exclude $a: $_\n"; $bad++; }
      }
      next;
    }
    $store++ if /^http-response\s+cache-store\b/;
    END { section_end(); exit($bad ? 1 : 0); }
  ' "$1"
}

files_with_cache() {
  grep -r -l -E '^\s*http-(request|response)\s+cache-(use|store)' "${root}/deploy" --include='*.cfg' | LC_ALL=C sort
}

# The $1 in the mutations below is a Perl capture group, not a shell variable.
# shellcheck disable=SC2016
if [[ "${1:-}" == --self-test ]]; then
  src="${root}/deploy/haproxy/cached.cfg"
  work="$(mktemp -d)"
  trap 'rm -rf "${work}"' EXIT
  fail=0
  mutate() { # mutate NAME PERL-EXPR
    perl -pe "$2" "${src}" >"${work}/$1.cfg"
    if check_file "${work}/$1.cfg" >/dev/null; then echo "FAIL self-test: $1 was not caught" >&2; fail=1
    else echo "ok   self-test: $1 is caught"; fi
  }
  check_file "${src}" >/dev/null || { echo "FAIL self-test: the unmodified config does not pass" >&2; exit 1; }
  mutate no-query-guard 's/\s*!has_query//'
  mutate no-auth-guard 's/\s*!has_auth//'
  mutate cookie-acl-changed 's/^(\s*acl has_cookie) .*/$1 req.hdr(x-unused) -m found/'
  mutate unless-condition 's/(cache-use s3cache) if /$1 unless has_auth || /'
  mutate store-without-use 's/^\s*http-request cache-use.*$//'
  exit "${fail}"
fi

if [[ $# -gt 0 ]]; then files=("$@"); else mapfile -t files < <(files_with_cache); fi
[[ ${#files[@]} -gt 0 ]] || { echo "check-cache-rules: no HAProxy config uses a cache"; exit 0; }
fail=0
for f in "${files[@]}"; do
  if check_file "${f}"; then echo "ok   ${f#"${root}/"}: cache rules exclude Authorization, cookies, session tokens and query strings"
  else fail=1; fi
done
exit "${fail}"
