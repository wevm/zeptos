#!/bin/sh
# The check a planted bug in src/core/hands.zig must fail: the lab. The integration check each bug
# must also fail is its `check` in specs/011-hands/tla/mutations.json.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked. The
# copy sits beside bindings/zig/core/json.zig, which it imports.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> for each of the
# two lab configs in build.zig.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/core/hands.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp "$file" "$out/hands.zig"
cp bindings/zig/core/json.zig "$out/json.zig"
"$zig" build-exe -O ReleaseSafe --dep hands --dep graph -Mroot=tests/labs/hands_lab.zig -Mhands="$out/hands.zig" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
"$out/lab" "$2" >/dev/null 2>&1
"$out/lab" "$3" >/dev/null 2>&1
