"""Recheck the upstream security advisory list against the saved mapping.

  advisories.py --version 1.0.7 --mapping advisories-1.0.7.json [--input raw.json]

Without --input the list is fetched with `gh api` (public, read only). Exit status 1 when:
  - an advisory is not in the mapping,
  - an advisory in the mapping now has a different affected or patched range,
  - the range of any advisory includes the version under test,
  - the mapping holds a verdict of "open" for an advisory.
Exit status 2 when the list cannot be fetched or a range cannot be parsed (decide by hand).
Drafts and embargoed advisories are invisible to this check; repeat it on decision day and upgrade day.
"""
import argparse
import json
import re
import subprocess
import sys

Version = tuple[int, int, int, tuple[tuple[int, str], ...] | None]


def parse_version(text: str) -> Version:
    t = text.strip().lstrip("v")
    if re.fullmatch(r"(alpha|beta|rc)\.\d+", t):  # bare pre-release names in old advisories
        t = "1.0.0-" + t
    m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.]+))?", t)
    if not m:
        raise ValueError(f"cannot parse version {text!r}")
    major, minor, patch = int(m[1]), int(m[2]), int(m[3])
    if major == 0 and minor == 1 and m[4]:  # the 0.1.0-alpha.N series is the 1.0.0-alpha.N series
        major, minor, patch = 1, 0, 0
    pre = None
    if m[4]:
        pre = tuple((0, f"{int(p):012d}") if p.isdigit() else (1, p) for p in m[4].split("."))
    return (major, minor, patch, pre)


def cmp(a: Version, b: Version) -> int:
    ka, kb = a[:3], b[:3]
    if ka != kb:
        return -1 if ka < kb else 1
    pa, pb = a[3], b[3]
    if pa == pb:
        return 0
    if pa is None:
        return 1
    if pb is None:
        return -1
    return -1 if pa < pb else 1


def in_range(version: Version, rng: str) -> bool:
    r = rng.strip()
    if not r or r.lower() in ("all versions", "*"):
        return True
    m = re.fullmatch(r"(\S+)\s+-\s+(\S+)", r)
    if m:
        return cmp(parse_version(m[1]), version) <= 0 and cmp(version, parse_version(m[2])) <= 0
    for part in r.split(","):
        pm = re.fullmatch(r"\s*(<=|>=|<|>|=)?\s*(\S+)\s*", part)
        if not pm:
            raise ValueError(f"cannot parse range {rng!r}")
        op = pm[1] or "="
        c = cmp(version, parse_version(pm[2]))
        ok = {"<": c < 0, "<=": c <= 0, ">": c > 0, ">=": c >= 0, "=": c == 0}[op]
        if not ok:
            return False
    return True


def load_list(path: str | None) -> list[dict]:
    if path:
        text = open(path, encoding="utf-8").read()
    else:
        p = subprocess.run(
            ["gh", "api", "repos/rustfs/rustfs/security-advisories", "--paginate"],
            capture_output=True, text=True, check=False,
        )
        if p.returncode != 0:
            print("cannot fetch the advisory list: " + p.stderr.strip()[:300], file=sys.stderr)
            sys.exit(2)
        text = p.stdout
    dec = json.JSONDecoder()
    i, items = 0, []
    while i < len(text):
        while i < len(text) and text[i].isspace():
            i += 1
        if i >= len(text):
            break
        obj, i = dec.raw_decode(text, i)
        items += obj if isinstance(obj, list) else [obj]
    return items


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", required=True, help="release version under test, for example 1.0.7")
    ap.add_argument("--mapping", required=True)
    ap.add_argument("--input", help="saved raw list instead of a live fetch")
    a = ap.parse_args()
    ver = parse_version(a.version)
    mapping = {m["id"]: m for m in json.load(open(a.mapping, encoding="utf-8"))["advisories"]}
    live = load_list(a.input)
    bad = 0
    print(f"{len(live)} advisories listed, {len(mapping)} in the mapping, version under test {a.version}")
    for adv in live:
        gid = adv["ghsa_id"]
        vulns = adv.get("vulnerabilities") or []
        if not vulns:
            print(f"FAIL {gid} no affected range published, decide by hand")
            bad += 1
            continue
        saved = mapping.get(gid)
        if saved is None:
            print(f"FAIL {gid} not in the mapping ({adv.get('severity')}): {adv.get('summary', '')[:80]}")
            bad += 1
        for v in vulns:
            rng = (v.get("vulnerable_version_range") or "").strip()
            pat = (v.get("patched_versions") or "").strip()
            if saved and (rng != saved["vulnerable_range"] or pat != saved["patched"]):
                print(f"FAIL {gid} range changed: was [{saved['vulnerable_range']}] fixed in [{saved['patched']}], now [{rng}] fixed in [{pat}]")
                bad += 1
            try:
                hit = in_range(ver, rng)
            except ValueError as e:
                print(f"FAIL {gid} {e}")
                return 2
            if hit and rng.lower() in ("all versions", "*", ""):
                # Some advisories publish "All versions" but also name the release that fixed them.
                try:
                    if pat and cmp(ver, parse_version(pat)) >= 0:
                        print(f"NOTE {gid} says [{rng}] but names fix {pat}, at or below {a.version}")
                        hit = False
                except ValueError:
                    pass
            if hit:
                print(f"FAIL {gid} range [{rng}] includes {a.version}")
                bad += 1
    for gid, m in mapping.items():
        if m["verdict"] == "open":
            print(f"FAIL {gid} verdict is open in the mapping")
            bad += 1
    mapping_doc = json.load(open(a.mapping, encoding="utf-8"))
    for u in mapping_doc.get("unpublished_known_in_code", []):
        if u["verdict"] == "open":
            print(f"WARN {u['id']} (not on the public list) is open in the mapping: {u['summary']}")
        elif u["verdict"] == "mitigated":
            print(
                f"WARN {u['id']} (not on the public list) is not fixed upstream: {u['summary']}. "
                "Mitigated for the service key by the Deny of sts:* in the init policy; keep item3.sts-denied in the acceptance run"
            )
    gone = sorted(set(mapping) - {x["ghsa_id"] for x in live})
    for gid in gone:
        print(f"WARN {gid} is in the mapping but no longer listed (withdrawn or hidden)")
    print("RESULT " + ("FAIL" if bad else "PASS") + f" ({bad} problems)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
