#!/bin/sh
# The checks a planted bug in src/core/turn.zig must fail: the module's unit tests and the lab.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy; without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <graph.dot>.
set -eu
zig=$1 dot=$2
file=${ZEPTOS_MUTANT:-src/core/turn.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" test "$file" >/dev/null 2>&1
"$zig" build-exe -O ReleaseSafe --dep turn --dep graph -Mroot=tests/labs/turn_lab.zig -Mturn="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
"$out/lab" "$dot" >/dev/null 2>&1
