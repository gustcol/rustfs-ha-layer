#!/usr/bin/env python3
"""Generate helm/rustfs-ha/templates/prometheusrule-ha.yaml from the plain rules file.

Usage:
  python3 -I scripts/gen_helm_rule.py            write the template
  python3 -I scripts/gen_helm_rule.py --check    exit 1 if the template is out of date

The plain rules file stays the single source of truth. This script wraps it in a
PrometheusRule, escapes Prometheus template braces so Helm leaves them alone, and
swaps the default HAProxy names for chart values.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

HA = Path(__file__).resolve().parent.parent
REPO = HA.parents[1]
SRC = HA / "rules" / "rustfs-ha-alerts.yml"
DST = REPO / "helm" / "rustfs-ha" / "templates" / "prometheusrule-ha.yaml"

# Literal text in the rules file -> Helm expression. Longest first.
SUBSTITUTIONS = [
    ("rustfs_(distributed|writer|readonly)", '{{ default "rustfs_(distributed|writer|readonly)" $hp.backendRegex }}'),
    ("rustfs_(distributed|readonly)", '{{ default "rustfs_(distributed|readonly)" $hp.readBackendRegex }}'),
    ('proxy="rustfs_writer"', 'proxy="{{ default "rustfs_writer" $hp.writerBackend }}"'),
    ('proxy="rustfs_readonly"', 'proxy="{{ default "rustfs_readonly" $hp.readonlyBackend }}"'),
    ("rustfs_frontend.*", '{{ default "rustfs_frontend.*" $hp.frontendRegex }}'),
    ("haproxy.*|rustfs.*", '{{ default "haproxy.*|rustfs.*" $pr.scrapeJobRegex }}'),
    ("blackbox.*", '{{ default "blackbox.*" $pr.blackboxJobRegex }}'),
    ("deploy/observability/README.md#", "{{ $runbook }}#"),
]

HEADER = """\
{{- /*
Generated from deploy/observability/rules/rustfs-ha-alerts.yml by
deploy/observability/scripts/gen_helm_rule.py. Do not edit by hand: change the
rules file and regenerate. Renders nothing unless prometheusRule.enabled is true.
Requires the Prometheus Operator CRDs (monitoring.coreos.com/v1).
*/ -}}
{{- $pr := default dict .Values.prometheusRule }}
{{- $hp := default dict $pr.haproxy }}
{{- $runbook := default "deploy/observability/README.md" $pr.runbookUrl }}
{{- if $pr.enabled }}
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: {{ include "rustfs.fullname" . }}-ha
  namespace: {{ default .Release.Namespace $pr.namespace }}
  labels:
    {{- include "rustfs.labels" . | nindent 4 }}
    {{- with .Values.commonLabels }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
    {{- with $pr.labels }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
spec:
  groups:
"""


def render() -> str:
    body_lines: list[str] = []
    started = False
    for line in SRC.read_text().splitlines():
        if not started:
            if line.strip() == "groups:":
                started = True
            continue
        if line.lstrip().startswith("#") or not line.strip():
            continue
        body_lines.append(line)
    body = "\n".join(body_lines)

    # Escape Prometheus template delimiters for Helm.
    body = re.sub(r"\{\{|\}\}", lambda m: '{{ "' + m.group(0) + '" }}', body)
    for old, new in SUBSTITUTIONS:
        body = body.replace(old, new)

    indented = "\n".join(("  " + ln) if ln else ln for ln in body.splitlines())
    return HEADER + indented + "\n{{- end }}\n"


def main() -> int:
    out = render()
    if "--check" in sys.argv:
        if not DST.exists() or DST.read_text() != out:
            print(f"{DST} is out of date, run scripts/gen_helm_rule.py")
            return 1
        print("helm template is in sync with the rules file")
        return 0
    DST.write_text(out)
    print(f"wrote {DST}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
