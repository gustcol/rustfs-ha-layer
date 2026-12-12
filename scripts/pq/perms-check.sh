#!/usr/bin/env bash
# Secret material is not readable by other users, on the host and inside the containers.
# Host: every file and directory under certs/ and secrets/, and .env, must have no bit for
# "other"; group access is allowed only for the dedicated group ENC_SECRET_GID (default 10443);
# the CA key, the OpenBao init files, the stats password and .env must be owner-only, and the
# top-level secrets/ directory must be 0700 or 0710 (nobody but the owner may list it).
# Containers: no file under the secret mount points of any running container of the stack is
# readable by "other".
# Usage: ENC_TOPOLOGY=readonly|distributed perms-check.sh
# shellcheck disable=SC2001  # sed is clearer than parameter expansion for indenting output
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env || exit 2
GID="${ENC_SECRET_GID:-10443}"

bad="$(python3 - "${ENC_DIR}" "${GID}" <<'PY'
import os, stat, sys
root, gid = sys.argv[1], int(sys.argv[2])
owner_only = ("certs/ca/ca.key", "secrets/stats-password", ".env")
problems = []
def check(path, rel):
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode):
        return
    mode = stat.S_IMODE(st.st_mode)
    if mode & 0o007:
        problems.append(f"{rel}: mode {mode:04o} has bits for other")
    if mode & 0o070 and st.st_gid != gid:
        problems.append(f"{rel}: group access (mode {mode:04o}) for gid {st.st_gid}, not {gid}")
    base = os.path.basename(rel)
    if rel in owner_only or (base.startswith("openbao-") and base.endswith(".json")):
        if mode & 0o077:
            problems.append(f"{rel}: must be owner-only, mode {mode:04o}")
for top in ("certs", "secrets"):
    for dp, dns, fns in os.walk(os.path.join(root, top)):
        for n in dns + fns:
            p = os.path.join(dp, n)
            check(p, os.path.relpath(p, root))
top = os.path.join(root, "secrets")
if os.path.isdir(top):
    m = stat.S_IMODE(os.lstat(top).st_mode)
    if m & 0o067:
        problems.append(f"secrets: top-level directory mode {m:04o}, expected 0700 or 0710")
env = os.path.join(root, ".env")
if os.path.exists(env):
    check(env, ".env")
print("\n".join(problems))
PY
)"
if [ -z "${bad}" ]; then pass "host: no secret or key file or directory is accessible to other users, group access only for gid ${GID}"; else fail "host: permission problems"; echo "${bad}" | sed 's/^/      /'; fi

found=0
for c in $(docker ps --format '{{.Names}}' --filter "name=^${ENC_PROJECT}-"); do
  docker exec "${c}" sh -c true >/dev/null 2>&1 || { info "${c}: no shell in the image, container-side check skipped"; continue; }
  out="$(docker exec "${c}" sh -c 'for d in /run/secrets /run/kms /run/seal /run/stats /tls /certs /tmp; do [ -d "$d" ] && find "$d" -maxdepth 2 -type f \( -name "*.pem" -o -name "*key*" -o -name "*secret*" -o -name "token" -o -name "*.hcl" -o -name "userlist.cfg" \) -perm /004 2>/dev/null; done' 2>/dev/null)"
  if [ -n "${out}" ]; then fail "${c}: world-readable secret material"; echo "${out}" | sed 's/^/      /'; else found=$((found + 1)); fi
done
if [ "${found}" -gt 0 ]; then pass "containers: no world-readable secret material in ${found} container(s) checked"; fi
summary
