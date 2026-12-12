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

## Supported versions

The supported line is the 1.0.7-ha releases, built from the `layer-1.0.7` branch. The `main` branch
will follow later. The alpha-era snapshot and its study (see [docs/HISTORY.md](docs/HISTORY.md)) are
kept in a private archive, are unsupported and known to be affected by published upstream advisories.
Do not deploy it.
