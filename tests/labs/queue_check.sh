#!/bin/sh
# The check a planted bug in src/core/queue.zig must fail: the lab. The integration check each bug
# must also fail is its `check` in specs/004-queue/tla/mutations.json.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> <Cap> <MaxSteps>
# <MaxSteers>
# for each of the three lab configs in build.zig.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/core/queue.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" build-exe -O ReleaseSafe --dep queue --dep graph -Mroot=tests/labs/queue_lab.zig -Mqueue="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
"$out/lab" "$2" "$3" "$4" "$5" >/dev/null 2>&1
"$out/lab" "$6" "$7" "$8" "$9" >/dev/null 2>&1
"$out/lab" "${10}" "${11}" "${12}" "${13}" >/dev/null 2>&1
