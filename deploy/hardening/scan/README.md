# Scan ignore files

These two files tell the scanners which findings to leave out of the pass/fail
gate in `scripts/hardening/scan-images.sh`.

- `trivyignore.yaml` is passed to Trivy with `--ignorefile`.
- `grype.yaml` is passed to Grype with `-c`.

Both start empty. An entry is added only after a real scan shows a finding that
is a false positive, or that has no fix and cannot be reached in this
deployment. "It is noisy" and "we will fix it later" are not reasons. Never add
a blanket rule (no wildcard ids, no severity-wide ignores).

## Rule: every entry needs id, reason, date and expiry

| Field   | Trivy (`vulnerabilities:` list)         | Grype (`ignore:` list)                      |
|---------|------------------------------------------|---------------------------------------------|
| id      | `id: CVE-...`                            | `vulnerability: CVE-...`                    |
| scope   | `paths:` or `purls:` where possible      | `package: {name, version}` where possible   |
| reason  | `statement: "added=...; reason: ..."`    | `reason: "added=... expires=...: ..."`      |
| date    | `added=YYYY-MM-DD` inside the statement  | `added=YYYY-MM-DD` inside the reason        |
| expiry  | `expired_at: YYYY-MM-DD`                 | `expires=YYYY-MM-DD` inside the reason      |

Trivy drops an entry by itself once `expired_at` has passed, so the finding comes
back and fails the gate. Grype has no expiry field, so the script reads the
`expires=` date from the reason text and fails the run when it is in the past.
Keep the expiry short (90 days at most) and write the concrete reason: which
package, why the vulnerable code path is not used, and what would change that.

Example (not active):

```yaml
# trivyignore.yaml
vulnerabilities:
  - id: CVE-2099-0001
    paths:
      - usr/lib/libexample.so.1
    statement: "added=2026-12-12; reason: the library is present but the affected parser is never called by this image"
    expired_at: 2027-03-12
```

```yaml
# grype.yaml
ignore:
  - vulnerability: CVE-2099-0001
    package:
      name: libexample
    reason: "added=2026-12-12 expires=2027-03-12: the affected parser is never called by this image"
```

## Scanner cache volume

The scripts keep the scanner databases and the Trivy checks bundle in a local
docker volume named `rustfs-hardening-scan-cache`. It exists only on the
machine that runs the scans, so repeated runs are quick and a fresh machine
downloads everything once. The databases are refreshed on each run when they
are out of date, which means the same image digest can produce different
results on a different day. Each report records the run date and the DB build
dates. Remove the cache with `docker volume rm rustfs-hardening-scan-cache`.
