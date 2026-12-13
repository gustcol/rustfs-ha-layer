"""Search text files for the markers, secrets and literals that leakgen.py wrote to patterns.json.

  leakscan.py PATTERNS [--labels] NAME=FILE [NAME=FILE ...]

For every file prints one line per pattern that occurs:
  HIT <name> <class> <pattern-name> count=<n> line=<first line number>
and, below it, the first matching line with every secret value replaced by <secret:NAME> and cut to 700 characters
(a hit on a secret itself prints no line). Ends with
  SUMMARY <name> lines=<n> hits=<n>
per file. With --labels, files in Prometheus text format also get a table of label names, the number of distinct
values and up to three example values. Exit status is always 0: the caller decides what a hit means.
Matching of markers and literals is case-insensitive; secrets match exactly.
"""
from __future__ import annotations

import json
import re
import sys


def main() -> int:
    pat = json.load(open(sys.argv[1], encoding="utf-8"))
    args = sys.argv[2:]
    labels = False
    if args and args[0] == "--labels":
        labels = True
        args = args[1:]
    secrets_ = pat["secrets"]
    plain = {name: value for name, value in pat["markers"].items()}
    lits = {lit: lit for lit in pat["literals"]}

    def redact(s: str) -> str:
        for n, v in secrets_.items():
            s = s.replace(v, f"<secret:{n}>")
        return s

    for arg in args:
        name, _, path = arg.partition("=")
        try:
            lines = open(path, encoding="utf-8", errors="replace").read().splitlines()
        except OSError as e:
            print(f"SUMMARY {name} unreadable {e.__class__.__name__}")
            continue
        total = 0
        groups = (("secret", secrets_, False), ("marker", plain, True), ("literal", lits, True))
        for cls, table, fold in groups:
            for pname, value in table.items():
                needle = value.lower() if fold else value
                first = 0
                count = 0
                for i, line in enumerate(lines, 1):
                    hay = line.lower() if fold else line
                    if needle in hay:
                        count += 1
                        if not first:
                            first = i
                if count:
                    total += count
                    print(f"HIT {name} {cls} {pname} count={count} line={first}")
                    if cls != "secret":
                        print("    " + redact(lines[first - 1])[:700])
        print(f"SUMMARY {name} lines={len(lines)} hits={total}")
        if labels:
            values: dict[str, set[str]] = {}
            for line in lines:
                if line.startswith("#") or "{" not in line:
                    continue
                body = line[line.index("{") + 1 : line.rindex("}")] if "}" in line else ""
                for k, v in re.findall(r'([A-Za-z_][A-Za-z0-9_]*)="((?:[^"\\]|\\.)*)"', body):
                    values.setdefault(k, set()).add(v)
            for k in sorted(values):
                ex = ",".join(redact(v)[:40] for v in sorted(values[k])[:3])
                print(f"LABEL {name} {k} distinct={len(values[k])} e.g. {ex}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
