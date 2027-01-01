#!/bin/sh
# The check a planted bug in src/hand/server.zig, src/hand/memory.zig or bindings/zig/host/hand.zig must
# fail: the hands sim over a fixed seed range. tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy, named after the
# file it patches. Without it the real files are checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# Each file imports its neighbors, so a copy sits in a copy of its directory.
cp -r src/hand "$out/hand"
cp -r bindings/zig/host "$out/host"
case "${ZEPTOS_MUTANT:-}" in
*-hand.zig) cp "$ZEPTOS_MUTANT" "$out/host/hand.zig" ;;
*-memory.zig) cp "$ZEPTOS_MUTANT" "$out/hand/memory.zig" ;;
?*) cp "$ZEPTOS_MUTANT" "$out/hand/server.zig" ;;
esac
printf 'pub const anthropic = true;\npub const openai = true;\npub const chat = true;\npub const gemini = true;\n' > "$out/families.zig"
# A Debug build compiles in seconds where ReleaseSafe takes minutes, and keeps every safety check.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep core --dep host -Mroot=bindings/zig/sim/hands.zig -Mcore=src/core/core.zig --dep core --dep engine --dep workspace --dep tree --dep hand --dep mcp -Mhost="$out/host/host.zig" --dep core --dep families --dep cells -Mengine=src/engine.zig -Mworkspace=src/workspace/workspace.zig --dep core -Mtree=src/tree/tree.zig --dep core --dep cells -Mhand="$out/hand/server.zig" -Mfamilies="$out/families.zig" --dep core -Mcells=src/cells/cells.zig --dep core -Mmcp=src/mcp/client.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
