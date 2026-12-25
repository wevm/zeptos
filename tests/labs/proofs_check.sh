#!/bin/sh
# The check a planted bug in a Lean proof must fail: Lean checks the file, and an error, a warning
# or a `sorry` it prints fails the check. tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <lean> <file.lean>.
set -eu
out=$("$1" "${ZEPTOS_MUTANT:-$2}" 2>&1) || exit 1
[ -z "$out" ]
