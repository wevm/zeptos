#!/bin/sh
# The checks a planted bug in src/core/tree.zig must fail: the module's unit tests and the lab.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> <MaxDepth> <Cap>
# <Budget> <Kin> for each of the five lab configs in build.zig.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/core/tree.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" test "$file" >/dev/null 2>&1
"$zig" build-exe -O ReleaseSafe --dep tree --dep graph -Mroot=tests/labs/tree_lab.zig -Mtree="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
shift
for _ in 1 2 3 4 5; do
    "$out/lab" "$1" "$2" "$3" "$4" "$5" >/dev/null 2>&1
    shift 5
done
