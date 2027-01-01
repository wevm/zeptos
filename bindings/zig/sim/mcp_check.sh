#!/bin/sh
# The check a planted bug in bindings/zig/host/mcp.zig, bindings/zig/host/dialer.zig, or src/mcp/client.zig must
# fail: the mcp sim over a fixed seed range. tools/mutate.zig sets ZEPTOS_MUTANT to the patched
# copy, named after the file it patches. Without it the real files are checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The host files import their neighbors, so a copy sits in a copy of their directory.
cp -r bindings/zig/host "$out/host"
cp src/mcp/client.zig "$out/client.zig"
case "${ZEPTOS_MUTANT:-}" in
*-mcp.zig) cp "$ZEPTOS_MUTANT" "$out/host/mcp.zig" ;;
*-dialer.zig) cp "$ZEPTOS_MUTANT" "$out/host/dialer.zig" ;;
*-client.zig) cp "$ZEPTOS_MUTANT" "$out/client.zig" ;;
?*) exit 3 ;;
esac
printf 'pub const anthropic = true;\npub const openai = true;\npub const chat = true;\npub const gemini = true;\n' > "$out/families.zig"
# A Debug build compiles in seconds where ReleaseSafe takes minutes, and keeps every safety check.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep host_mcp -Mroot=bindings/zig/sim/mcp.zig --dep core --dep engine --dep mcp -Mhost_mcp="$out/host/mcp.zig" --dep core --dep families --dep cells -Mengine=src/engine.zig -Mcore=src/core/core.zig --dep core -Mmcp="$out/client.zig" -Mfamilies="$out/families.zig" --dep core -Mcells=src/cells/cells.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
