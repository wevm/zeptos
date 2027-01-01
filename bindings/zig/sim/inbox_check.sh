#!/bin/sh
# The check a planted bug in bindings/zig/host/inbox.zig must fail: the inbox sim over a fixed seed range.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-bindings/zig/host/inbox.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
printf 'pub const anthropic = true;\npub const openai = true;\npub const chat = true;\npub const gemini = true;\n' > "$out/families.zig"
# A Debug build compiles in seconds where ReleaseSafe takes minutes, and keeps every safety check.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
# inbox.zig imports its neighbors, so the copy sits in a copy of bindings/zig/host.
cp -r bindings/zig/host "$out/host"
cp "$file" "$out/host/inbox.zig"
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep engine --dep host -Mroot=bindings/zig/sim/inbox.zig --dep core --dep families --dep cells -Mengine=src/engine.zig --dep core --dep engine --dep workspace --dep tree --dep hand --dep mcp -Mhost="$out/host/host.zig" -Mcore=src/core/core.zig -Mfamilies="$out/families.zig" -Mworkspace=src/workspace/workspace.zig --dep core -Mtree=src/tree/tree.zig --dep core --dep cells -Mhand=src/hand/server.zig --dep core -Mcells=src/cells/cells.zig --dep core -Mmcp=src/mcp/client.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
