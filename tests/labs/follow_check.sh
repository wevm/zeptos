#!/bin/sh
# The check a planted bug in src/core/follow.zig must fail: the lab. The integration check each bug
# must also fail is its `check` in specs/009-follow/tla/mutations.json.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> <Cap> <PendCap> for
# each of the three lab configs in build.zig.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/core/follow.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" build-exe -O ReleaseSafe --dep follow --dep graph -Mroot=tests/labs/follow_lab.zig -Mfollow="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
"$out/lab" "$2" "$3" "$4" >/dev/null 2>&1
"$out/lab" "$5" "$6" "$7" >/dev/null 2>&1
"$out/lab" "$8" "$9" "${10}" >/dev/null 2>&1
