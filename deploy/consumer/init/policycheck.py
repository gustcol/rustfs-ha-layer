"""Fail-closed check of a bucket policy document.

A bucket policy counts as private only when every part of it can be shown to grant nothing to
anonymous or wildcard principals. Anything unexpected (a shape this code does not know, a missing
field, an unparseable document) is reported as a problem, never skipped.
"""
from __future__ import annotations

import json
from typing import Any


def _principal_values(p: Any) -> list[Any] | None:
    """Flatten a Principal into its string values, or None if the shape is unknown."""
    if isinstance(p, str):
        return [p]
    if isinstance(p, list):
        return list(p) if p else None
    if isinstance(p, dict):
        if not p:
            return None
        out: list[Any] = []
        for v in p.values():
            if isinstance(v, str):
                out.append(v)
            elif isinstance(v, list) and v:
                out.extend(v)
            else:
                return None
        return out
    return None


def _specific(value: Any) -> bool:
    """True for a string that names one principal: no wildcard characters, not empty."""
    return isinstance(value, str) and value.strip() != "" and not any(c in value for c in "*?")


def statement_problems(stmt: Any) -> list[str]:
    """Reasons a single statement is not provably private (empty list means private)."""
    if not isinstance(stmt, dict):
        return ["statement is not an object"]
    effect = stmt.get("Effect")
    if not isinstance(effect, str):
        return ["Effect is missing or not a string"]
    effect = effect.strip().lower()
    if effect == "deny":
        return []
    if effect != "allow":
        return [f"unknown Effect {effect!r}"]
    if "NotPrincipal" in stmt:
        return ["Allow with NotPrincipal (everyone except the listed principals)"]
    if "Principal" not in stmt:
        return ["Allow without a Principal"]
    values = _principal_values(stmt["Principal"])
    if values is None:
        return ["Principal has an unknown or empty form"]
    bad = [v for v in values if not _specific(v)]
    if bad:
        return ["Allow for a wildcard or malformed principal"]
    return []


def policy_problems(doc: Any) -> list[str]:
    """Reasons the whole bucket policy is not provably private (empty list means private)."""
    if not isinstance(doc, dict):
        return ["policy document is not a JSON object"]
    if "Statement" not in doc:
        return ["policy has no Statement"]
    statements = doc["Statement"]
    if isinstance(statements, dict):
        statements = [statements]
    if not isinstance(statements, list) or not statements:
        return ["Statement is empty or has an unknown form"]
    problems: list[str] = []
    for i, stmt in enumerate(statements):
        problems += [f"statement {i}: {p}" for p in statement_problems(stmt)]
    return problems


def text_problems(text: str) -> list[str]:
    """Same as policy_problems for the raw response body; unparseable text is a problem."""
    try:
        doc = json.loads(text)
    except ValueError:
        return ["policy document is not valid JSON"]
    return policy_problems(doc)
