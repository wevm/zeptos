#!/bin/sh
# The checks a planted bug in src/core/journal.zig must fail: the lab and the J2 unit test. The
# integration check each bug must also fail is its `check` in specs/006-journal/tla/mutations.json.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then the <graph.dot> of each of the
# lab configs in build.zig.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/core/journal.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" test "$file" >/dev/null 2>&1
"$zig" build-exe -O ReleaseSafe --dep journal --dep graph -Mroot=tests/labs/journal_lab.zig -Mjournal="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
shift
for graph in "$@"; do "$out/lab" "$graph" >/dev/null 2>&1; done
