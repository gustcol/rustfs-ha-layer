#!/usr/bin/env bash
# Check a commit message file: English, subject of at most 72 characters, and no mention of how
# the change was produced (tools, vendors, co-author or generated-by trailers).
#
#   tools/lint/commit-msg-check.sh MESSAGE-FILE
#   printf '%s\n' "subject" | tools/lint/commit-msg-check.sh -
#
# Exit status: 0 accepted, 1 rejected, 2 usage error.
set -euo pipefail

src="${1:--}"
if [[ "${src}" == "-" ]]; then
  msg="$(cat)"
else
  [[ -r "${src}" ]] || { echo "commit-msg: cannot read ${src}" >&2; exit 2; }
  msg="$(cat "${src}")"
fi

# What git would keep: no comment lines, nothing after the scissors line.
msg="$(printf '%s\n' "${msg}" | sed -e '/^# ------------------------ >8 ------------------------$/,$d' -e '/^#/d')"
subject="$(printf '%s\n' "${msg}" | sed -n '/[^[:space:]]/{p;q;}')"

problems=()

if [[ -z "${subject}" ]]; then
  echo "commit-msg: the message is empty" >&2
  exit 1
fi

# Merge commits and reverts get their subject from git.
generated=0
if [[ "${subject}" =~ ^(Merge|Revert)[[:space:]] ]]; then generated=1; fi

if [[ "${generated}" -eq 0 && ${#subject} -gt 72 ]]; then
  problems+=("subject is ${#subject} characters, the limit is 72")
fi

# Patterns are written in pieces so that this file does not contain the words it rejects.
t1='\bA''I\b|\bA\.I\.|c''laude|anthr''opic|\bL''LMs?\b|copi''lot|chat''gpt|open''ai|\bgpt[- ]?[0-9]'
t2='co''dex|gem''ini|assis''tants?|auto''mation tools?|\bagentic\b|co-?auth''ored-?by|generat''ed (with|by)'
banned="${t1}|${t2}"
hit="$(printf '%s\n' "${msg}" | LC_ALL=C grep -o -i -E "${banned}" | head -n 3 | tr '\n' ' ' || true)"
if [[ -n "${hit}" ]]; then
  problems+=("the message says how the change was produced; describe the change only (found: ${hit% })")
fi

# English: plain ASCII (trailers such as Signed-off-by may carry an accented name), and none of
# the common words of the languages commits were once written in here.
body_no_trailers="$(printf '%s\n' "${msg}" | grep -v -E '^[A-Za-z-]+-by:' || true)"
if LC_ALL=C grep -q '[^[:print:][:space:]]' <<<"${body_no_trailers}"; then
  problems+=("the message has non-ASCII characters; write it in plain English")
fi
foreign='\b(n.o|para|uma|voc.|corrige|corrigir|adiciona|adicionar|atualiza|atualizar|remover|ajusta|ajustar|configura..o|mudan.a|arquivo|pasta|het|een|voor|niet|naar|toevoegen|verwijder|aanpassen|und|nicht|hinzuf|beheben|las|una|arreglar|pour|avec|dans|corriger|ajouter)\b'
words="$(printf '%s\n' "${body_no_trailers}" | LC_ALL=C grep -o -i -E "${foreign}" | tr '[:upper:]' '[:lower:]' | sort -u | tr '\n' ' ' || true)"
nwords="$(printf '%s' "${words}" | wc -w | tr -d ' ')"
if [[ "${nwords}" -ge 2 ]]; then
  problems+=("the message does not look like English (found: ${words% })")
fi

if [[ ${#problems[@]} -gt 0 ]]; then
  echo "commit-msg: rejected" >&2
  for p in "${problems[@]}"; do echo "  - ${p}" >&2; done
  exit 1
fi
