#!/usr/bin/env bash
# Scan files for details that must not be published: private addresses, home directories,
# private keys, and any term from a local policy file (machine, account and project names).
#
#   tools/check-private.sh                         scan the files git tracks or would track
#   tools/check-private.sh --root DIR              scan every regular file under DIR
#   tools/check-private.sh --policy FILE ...       add a local policy file (repeatable)
#   tools/check-private.sh --require-policy        fail when no local policy file was given
#
# The local policy file can also come from RUSTFS_HA_POLICY (a path) or RUSTFS_HA_POLICY_TEXT
# (the file contents, which is how CI passes a repository secret). Policy format: tools/policy.tsv.
# Exit status: 0 clean, 1 hits found, 2 usage or setup error.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "${here}/.." && pwd)"
root=""
require_policy=0
policies=("${here}/policy.tsv")
tmp_policy=""

cleanup() { if [[ -n "${tmp_policy}" ]]; then rm -f "${tmp_policy}"; fi; }
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) root="${2:?--root needs a directory}"; shift 2 ;;
    --policy) policies+=("${2:?--policy needs a file}"); shift 2 ;;
    --require-policy) require_policy=1; shift ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "check-private: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -n "${RUSTFS_HA_POLICY:-}" ]]; then
  policies+=("${RUSTFS_HA_POLICY}")
fi
if [[ -n "${RUSTFS_HA_POLICY_TEXT:-}" ]]; then
  tmp_policy="$(mktemp)"
  printf '%s\n' "${RUSTFS_HA_POLICY_TEXT}" >"${tmp_policy}"
  policies+=("${tmp_policy}")
fi

for p in "${policies[@]}"; do
  [[ -r "${p}" ]] || { echo "check-private: cannot read policy file ${p}" >&2; exit 2; }
done
if [[ ${#policies[@]} -lt 2 ]]; then
  if [[ "${require_policy}" -eq 1 ]]; then
    echo "check-private: no local policy file given (use --policy, RUSTFS_HA_POLICY or RUSTFS_HA_POLICY_TEXT)" >&2
    exit 2
  fi
  echo "check-private: warning: only the generic rules in tools/policy.tsv are active" >&2
fi

list_files() {
  if [[ -n "${root}" ]]; then
    (cd "${root}" && find . -type f -print0)
  else
    git -C "${repo}" ls-files -z --cached --others --exclude-standard
  fi
}

scan_root="${root:-${repo}}"
policy_list="$(printf '%s\n' "${policies[@]}")"

list_files | SCAN_ROOT="${scan_root}" POLICY_FILES="${policy_list}" perl -e '
use strict;
use warnings;

my (@terms, @allow);
my $pfn = 0;
for my $pf (split /\n/, $ENV{POLICY_FILES}) {
  $pfn++;
  my $local = $pfn > 1;
  open(my $fh, "<", $pf) or die "cannot open $pf: $!\n";
  while (my $line = <$fh>) {
    chomp $line;
    $line =~ s/\r$//;
    next if $line =~ /^\s*(#|$)/;
    my @f = split /\t/, $line, -1;
    if ($f[0] eq "term" && defined $f[1] && length $f[1]) {
      my $re = eval { qr/$f[1]/i };
      die "bad term regex in $pf: $f[1]\n" unless $re;
      # Terms from a local policy are private themselves: report them by number only.
      my $label = $local ? "local term " . (scalar(@terms) + 1) : "/$f[1]/";
      push @terms, [$label, $re, $local];
    } elsif ($f[0] eq "allow" && @f >= 3) {
      push @allow, [$f[1], $f[2]];
    }
  }
  close $fh;
}

my $hits = 0;
local $/ = "\0";
while (my $path = <STDIN>) {
  chomp $path;
  $path =~ s{^\./}{};
  next if $path eq "tools/policy.tsv";
  next if $path =~ m{(^|/)\.git/};
  for my $t (@terms) {
    if ($path =~ $t->[1]) {
      print "$path: file name matches $t->[0]\n";
      $hits++;
    }
  }
  my $full = "$ENV{SCAN_ROOT}/$path";
  next if -l $full;
  next unless -f $full && -T $full;
  open(my $fh, "<", $full) or do { warn "cannot read $path: $!\n"; next; };
  local $/ = "\n";
  my $n = 0;
  LINE: while (my $line = <$fh>) {
    $n++;
    chomp $line;
    # An allow row removes its reviewed text from the line; the rest of the line is still checked.
    my $scan = $line;
    for my $a (@allow) {
      next unless $a->[0] eq $path;
      my $s = $a->[1];
      $scan =~ s/\Q$s\E//g;
    }
    for my $t (@terms) {
      next unless $scan =~ $t->[1];
      my $show = length($line) > 160 ? substr($line, 0, 160) . "..." : $line;
      $show = "(line not shown)" if $t->[2];
      print "$path:$n: matches $t->[0]: $show\n";
      $hits++;
      next LINE;
    }
  }
  close $fh;
}
if ($hits) {
  print STDERR "check-private: $hits hit(s)\n";
  exit 1;
}
print STDERR "check-private: clean\n";
exit 0;
'
