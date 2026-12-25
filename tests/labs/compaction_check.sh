#!/bin/sh
# The check a planted bug in src/core/compaction.zig must fail: the lab, on its three configs.
# The integration check each bug must also fail is its `check` in
# specs/005-compaction/tla/mutations.json. tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy.
# Without it the real file is checked. The copy sits beside journal.zig, which the module imports.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> <Limit> <Provider>
# for each of the three lab configs in build.zig.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/core/compaction.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp "$file" "$out/compaction.zig"
cp src/core/journal.zig "$out/journal.zig"
"$zig" build-exe -O ReleaseSafe --dep compaction --dep graph -Mroot=tests/labs/compaction_lab.zig -Mcompaction="$out/compaction.zig" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
"$out/lab" "$2" "$3" "$4" >/dev/null 2>&1
"$out/lab" "$5" "$6" "$7" >/dev/null 2>&1
"$out/lab" "$8" "$9" "${10}" >/dev/null 2>&1
