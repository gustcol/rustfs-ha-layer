#!/usr/bin/env bash
# Helpers shared by the integration scripts. Source this file, do not run it.
# shellcheck shell=bash

# step NAME: announce a step and remember it, so the final FAIL line can name it. The name goes
# through a file because some steps run in child processes.
step() {
  printf '=== %s\n' "$1"
  if [[ -n "${CI_STEP_FILE:-}" ]]; then printf '%s\n' "$1" >"${CI_STEP_FILE}"; fi
}

# bounded_tail N: copy at most the last N lines of stdin to stdout.
bounded_tail() { tail -n "${1:-50}"; }
