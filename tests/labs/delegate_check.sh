#!/bin/sh
# The check a planted bug in src/core/delegate.zig must fail: the lab. The integration check each
# bug must also fail is its `check` in specs/012-delegate/tla/mutations.json.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> for each of the
# two lab configs in build.zig.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/core/delegate.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp "$file" "$out/delegate.zig"
"$zig" build-exe -O ReleaseSafe --dep delegate --dep graph -Mroot=tests/labs/delegate_lab.zig -Mdelegate="$out/delegate.zig" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1 || exit 3
"$out/lab" "$2" >/dev/null 2>&1
"$out/lab" "$3" >/dev/null 2>&1
