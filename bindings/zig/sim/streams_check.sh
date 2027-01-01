#!/bin/sh
# The check a planted bug in src/core/sse.zig, src/core/protocol, src/reply.zig, or src/engine.zig
# must fail: the streams sim over a fixed seed range. tools/mutate.zig sets ZEPTOS_MUTANT to the
# patched copy, named after the file it patches. Without it the real files are checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The files import their neighbors, so a copy sits in a copy of its directory.
cp -r src/core "$out/core"
cp src/engine.zig src/reply.zig src/schema.zig src/summary.zig src/transcript.zig "$out/"
case "${ZEPTOS_MUTANT:-}" in
*-sse.zig) cp "$ZEPTOS_MUTANT" "$out/core/sse.zig" ;;
*-json.zig) cp "$ZEPTOS_MUTANT" "$out/core/json.zig" ;;
*-anthropic_messages.zig) cp "$ZEPTOS_MUTANT" "$out/core/protocol/anthropic_messages.zig" ;;
*-openai_responses.zig) cp "$ZEPTOS_MUTANT" "$out/core/protocol/openai_responses.zig" ;;
*-reply.zig) cp "$ZEPTOS_MUTANT" "$out/reply.zig" ;;
*-engine.zig) cp "$ZEPTOS_MUTANT" "$out/engine.zig" ;;
?*) exit 3 ;;
esac
printf 'pub const anthropic = true;\npub const openai = true;\npub const chat = true;\npub const gemini = true;\n' > "$out/families.zig"
# A Debug build compiles in seconds where ReleaseSafe takes minutes, and keeps every safety check.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep engine --dep contract -Mroot=bindings/zig/sim/streams.zig --dep core --dep families --dep cells -Mengine="$out/engine.zig" -Mcore="$out/core/core.zig" -Mfamilies="$out/families.zig" -Mcontract=tools/mock/contract.zig --dep core -Mcells=src/cells/cells.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
