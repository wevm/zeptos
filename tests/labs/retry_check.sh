#!/bin/sh
# The check a planted bug in src/core/retry.zig must fail: the lab, and the R8 unit test. The integration check each bug
# must also fail is its `check` in specs/003-retry/tla/mutations.json.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> <tools_off>
# <index> <seed> for each lab config in build.zig.
set -eu
zig=$1
shift
file=${ZEPTOS_MUTANT:-src/core/retry.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" test "$file" >/dev/null 2>&1
"$zig" build-exe -O ReleaseSafe --dep retry --dep graph -Mroot=tests/labs/retry_lab.zig -Mretry="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
while [ $# -ge 4 ]; do
  "$out/lab" "$1" "$2" "$3" "$4" >/dev/null 2>&1
  shift 4
done
