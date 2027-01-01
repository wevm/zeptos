#!/bin/sh
# The check a planted bug in src/tree/tree.zig must fail: the tree sim over a fixed seed range.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/tree/tree.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# A Debug build compiles in seconds where ReleaseSafe takes minutes, and keeps every safety check.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep core --dep tree -Mroot=bindings/zig/sim/tree.zig -Mcore=src/core/core.zig --dep core -Mtree="$file" -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
