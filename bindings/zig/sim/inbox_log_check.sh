#!/bin/sh
# The check a planted bug in src/inbox/log.zig or bindings/zig/sdk/inbox.zig must fail: the inbox_log sim
# over a fixed seed range. tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy, named after the
# file it patches. Without it the real files are checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The SDK's files import their neighbors, so a copy sits in a copy of its directory.
cp -r bindings/zig/sdk "$out/sdk"
file=src/inbox/log.zig
case "${ZEPTOS_MUTANT:-}" in
*-inbox.zig) cp "$ZEPTOS_MUTANT" "$out/sdk/inbox.zig" ;;
?*) file=$ZEPTOS_MUTANT ;;
esac
printf 'pub const anthropic = true;\npub const openai = true;\npub const chat = true;\npub const gemini = true;\n' > "$out/families.zig"
# A Debug build compiles in seconds where ReleaseSafe takes minutes, and keeps every safety check.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep zeptos -Mroot=bindings/zig/sim/inbox_log.zig --dep core --dep engine --dep host --dep inbox --dep remote -Mzeptos="$out/sdk/zeptos.zig" -Mcore=src/core/core.zig --dep core --dep families --dep cells -Mengine=src/engine.zig --dep core --dep engine --dep workspace --dep tree --dep hand --dep mcp -Mhost=bindings/zig/host/host.zig --dep core -Minbox="$file" --dep core --dep inbox -Mremote=src/remote/remote.zig -Mfamilies="$out/families.zig" -Mworkspace=src/workspace/workspace.zig --dep core -Mtree=src/tree/tree.zig --dep core --dep cells -Mhand=src/hand/server.zig --dep core -Mcells=src/cells/cells.zig --dep core -Mmcp=src/mcp/client.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
