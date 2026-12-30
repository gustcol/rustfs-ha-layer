# Security policy

## What this policy covers

This repository holds deployment files, scripts, a derived Helm chart and documentation. Report
problems in those here: for example a compose file that exposes a port it should not, a script that
leaks a secret, an HAProxy or Helm setting that weakens TLS, or a check that misses something it
claims to catch.

Problems in the RustFS server itself, or in the official `rustfs/rustfs` image, are not ours to fix.
Report them to the RustFS project as its security policy describes:
<https://github.com/rustfs/rustfs/security>.

## How to report

Use GitHub's private vulnerability reporting on this repository: the **Security** tab, then
**Report a vulnerability**. Please do not open a public issue for a vulnerability.

Include the file and line, what an attacker gains, and how to reproduce it. You should get a first
answer within a week. This is a small volunteer project, so fixes may take longer; the advisory will
say so.

## Advisories that affect the pinned RustFS

The layer pins RustFS 1.0.7. Nine upstream advisories published on 2026-12-21 cover that version, and they say
1.1.0 fixes all of them. This layer has not been tested in full on 1.1.0 yet. "Exposed" below means a
configuration of this layer, as shipped or as its documents describe, can be hit.

| Advisory | Severity | What it is | Is this layer exposed? |
| --- | --- | --- | --- |
| [GHSA-5w3q-7xwp-p66h](https://github.com/rustfs/rustfs/security/advisories/GHSA-5w3q-7xwp-p66h) | high | A bucket policy could override an explicit IAM deny | Yes, if you deny an S3 action in an IAM policy and a bucket policy grants it. Reproduced on the pinned 1.0.7; 1.1.0 refuses. |
| [GHSA-j5h3-x9gm-6wg3](https://github.com/rustfs/rustfs/security/advisories/GHSA-j5h3-x9gm-6wg3) | high | Swift bulk operations skipped a write check | No: Swift is a build feature the upstream release build does not enable. Checked in the source, not against the image. |
| [GHSA-qfcc-546r-4946](https://github.com/rustfs/rustfs/security/advisories/GHSA-qfcc-546r-4946) | high | Console PDF preview could run other content | No with the shipped compose files and chart, which turn the console off. Yes if you turn it on. |
| [GHSA-f2x7-m8gh-p9q7](https://github.com/rustfs/rustfs/security/advisories/GHSA-f2x7-m8gh-p9q7) | medium | Multipart uploads could exceed a bucket quota | Only with a bucket hard quota. The layer sets none. |
| [GHSA-552w-rwrw-7vcg](https://github.com/rustfs/rustfs/security/advisories/GHSA-552w-rwrw-7vcg) | medium | A tier bucket name could redirect outbound requests | Only with a remote storage tier. The layer configures none. |
| [GHSA-273p-cwvc-x8f8](https://github.com/rustfs/rustfs/security/advisories/GHSA-273p-cwvc-x8f8) | medium | An incomplete legal hold update could clear a hold | Yes if you use Object Lock legal holds. |
| [GHSA-8j3r-vh3g-cf53](https://github.com/rustfs/rustfs/security/advisories/GHSA-8j3r-vh3g-cf53) | medium | Policy variables could widen a resource match | Only with policy variables such as `${aws:username}`. The shipped policies use none. |
| [GHSA-6q2w-qq72-9qxc](https://github.com/rustfs/rustfs/security/advisories/GHSA-6q2w-qq72-9qxc) | medium | Table catalog credentials could outlive an identity change | The layer does not use the table catalog. Whether it answers without configuration: not checked. |
| [GHSA-q3g5-fj37-x2h4](https://github.com/rustfs/rustfs/security/advisories/GHSA-q3g5-fj37-x2h4) | medium | Delete recovery could stall on unrelated child objects | Possibly, on any 1.0.5 to 1.0.7 deployment. Not reproduced. |

The 1.0.4 image that the replica stacks use is in the range of all of these except GHSA-qfcc-546r-4946 and
GHSA-q3g5-fj37-x2h4. Code references and the method are in
[docs/ADVISORIES-1.0.7.md](docs/ADVISORIES-1.0.7.md).

## Supported versions

The supported line is the 1.0.7-ha releases, tagged from the `main` branch. The alpha-era snapshot and its study (see [docs/HISTORY.md](docs/HISTORY.md)) are
kept in a private archive, are unsupported and known to be affected by published upstream advisories.
Do not deploy it.
