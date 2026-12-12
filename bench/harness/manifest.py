"""Write manifest.json: facts about the host, the images and the tools for one run.

Nothing that identifies the machine is written: no hostname, addresses, serial numbers,
pool or dataset names. Free-text notes come from the pin file and are the operator's
responsibility.
"""

import argparse
import json
import os
import platform
import re
import subprocess
import sys
from typing import Any


def run(cmd: list[str]) -> str:
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=60, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return out.stdout.strip()


def read(path: str) -> str:
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return ""


def cpu_facts() -> dict[str, Any]:
    info = run(["lscpu"])
    fields: dict[str, str] = {}
    for line in info.splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            fields[k.strip()] = v.strip()
    flags = fields.get("Flags", "").split()
    wanted = ["aes", "vaes", "vpclmulqdq", "pclmulqdq", "avx2", "avx512f", "sha_ni"]
    numa = {k: v for k, v in fields.items() if k.startswith("NUMA node") and "CPU(s)" in k}
    return {
        "model": fields.get("Model name", ""),
        "logical_cpus": fields.get("CPU(s)", ""),
        "sockets": fields.get("Socket(s)", ""),
        "cores_per_socket": fields.get("Core(s) per socket", ""),
        "threads_per_core": fields.get("Thread(s) per core", ""),
        "numa_nodes": fields.get("NUMA node(s)", ""),
        "numa_cpu_layout": numa,
        "l3_cache": fields.get("L3 cache", ""),
        "flags_present": [f for f in wanted if f in flags],
        "flags_absent": [f for f in wanted if f not in flags],
        "governor": read("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"),
        "smt_active": read("/sys/devices/system/cpu/smt/active"),
    }


def mem_gib() -> float:
    for line in read("/proc/meminfo").splitlines():
        if line.startswith("MemTotal:"):
            return round(int(line.split()[1]) / 1048576, 1)
    return 0.0


def storage_facts(data_root: str) -> dict[str, Any]:
    probe = data_root
    while probe and not os.path.exists(probe):
        probe = os.path.dirname(probe)
    fstype = run(["findmnt", "-no", "FSTYPE", "-T", probe or "/"])
    source = run(["findmnt", "-no", "SOURCE", "-T", probe or "/"])
    out: dict[str, Any] = {"filesystem": fstype}
    if fstype == "zfs" and source:
        props = run(
            ["zfs", "get", "-H", "-o", "property,value",
             "compression,recordsize,primarycache,sync,atime,compressratio", source]
        )
        out["zfs_properties"] = dict(
            line.split("\t", 1) for line in props.splitlines() if "\t" in line
        )
        arc = read("/sys/module/zfs/parameters/zfs_arc_max")
        out["zfs_arc_max_gib"] = round(int(arc) / 2**30, 1) if arc.isdigit() and int(arc) else "default"
    df = run(["df", "-B1", "--output=size,avail", probe or "/"]).splitlines()
    if len(df) > 1:
        size, avail = df[1].split()
        out["fs_size_gib"] = round(int(size) / 2**30)
        out["fs_free_gib"] = round(int(avail) / 2**30)
    return out


def image_facts(image: str) -> dict[str, Any]:
    raw = run(["docker", "image", "inspect", image])
    if not raw:
        return {"reference": image, "error": "not found"}
    data = json.loads(raw)[0]
    labels = data.get("Config", {}).get("Labels") or {}
    return {
        "reference": image,
        "id": data.get("Id", ""),
        "repo_digests": data.get("RepoDigests", []),
        "created": data.get("Created", ""),
        "labels": labels,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--host-label", required=True)
    ap.add_argument("--data-root", required=True)
    ap.add_argument("--server-image", required=True)
    ap.add_argument("--tools-image", required=True)
    ap.add_argument("--source-commit", default="unknown")
    ap.add_argument("--note", action="append", default=[], help="key=value pairs")
    args = ap.parse_args()

    tools_info = run(["docker", "run", "--rm", "--name", "rustfsha-perf-manifest",
                      args.tools_image, "sh", "-c",
                      "cat /etc/warp.buildinfo; oha --version"])
    docker_ver = run(["docker", "version", "--format", "{{.Server.Version}}"])
    go_line = re.search(r"go\d+\.\d+(\.\d+)?", tools_info)
    manifest: dict[str, Any] = {
        "host_label": args.host_label,
        "date_utc": run(["date", "-u", "+%Y-%m-%dT%H:%M:%SZ"]),
        "kernel": platform.release(),
        "cpu": cpu_facts(),
        "memory_gib": mem_gib(),
        "storage": storage_facts(args.data_root),
        "docker_version": docker_ver,
        "server_image": image_facts(args.server_image),
        "tools_image": image_facts(args.tools_image),
        "source_commit": args.source_commit,
        "warp_go_toolchain": go_line.group(0) if go_line else "unknown",
        "tool_versions_raw": tools_info.splitlines()[-1:] + [
            ln for ln in tools_info.splitlines() if ln.startswith(("\tmod", "/out/warp"))
        ],
        "notes": dict(n.split("=", 1) for n in args.note if "=" in n),
    }
    with open(args.out, "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, indent=2, sort_keys=True)
        fh.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
