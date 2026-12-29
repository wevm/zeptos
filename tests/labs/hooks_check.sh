#!/bin/sh
# The check a planted bug in src/engine.zig must fail for the hooks chapter: the lab, which drives
# the engine along the graphs of its three configs. The integration check each bug must also fail
# is its `check` in specs/015-hooks/tla/mutations.json. tools/mutate.zig sets ZEPTOS_MUTANT to the
# patched copy. Without it the real file is checked. The copy sits beside the files the engine
# imports. Thin wrapper (AGENTS.md): no logic of its own.
# Args: <zig> <graph.dot> <graph.dot> <graph.dot>.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/engine.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp "$file" "$out/engine.zig"
cp src/reply.zig "$out/reply.zig"
cp src/schema.zig "$out/schema.zig"
cp src/summary.zig "$out/summary.zig"
cp src/transcript.zig "$out/transcript.zig"
printf 'pub const anthropic = true;\npub const openai = true;\npub const chat = true;\npub const gemini = true;\n' > "$out/families.zig"
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O ReleaseSafe --cache-dir "$out/cache" --dep engine --dep graph -Mroot=tests/labs/hooks_lab.zig --dep core --dep families --dep cells -Mengine="$out/engine.zig" -Mcore=src/core/core.zig -Mfamilies="$out/families.zig" --dep core -Mcells=src/cells/cells.zig -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1 || exit 3
"$out/lab" "$2" >/dev/null 2>&1
"$out/lab" "$3" >/dev/null 2>&1
"$out/lab" "$4" >/dev/null 2>&1
