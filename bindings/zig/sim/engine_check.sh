#!/bin/sh
# The check a planted bug in src/engine.zig must fail: the engine sim over a fixed seed range.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
file=${ZEPTOS_MUTANT:-src/engine.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The engine imports reply.zig, schema.zig, summary.zig, and transcript.zig beside it, so the
# copy gets them too.
cp "$file" "$out/engine.zig"
cp src/reply.zig "$out/reply.zig"
cp src/schema.zig "$out/schema.zig"
cp src/summary.zig "$out/summary.zig"
cp src/transcript.zig "$out/transcript.zig"
printf 'pub const anthropic = true;\npub const openai = true;\npub const chat = true;\npub const gemini = true;\n' > "$out/families.zig"
# A Debug build compiles in seconds where ReleaseSafe takes minutes, and keeps every safety check.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep engine --dep contract --dep exchange -Mroot=bindings/zig/sim/engine.zig --dep core --dep families --dep cells -Mengine="$out/engine.zig" -Mcore=src/core/core.zig -Mfamilies="$out/families.zig" -Mcontract=tools/mock/contract.zig -Mexchange=tools/mock/exchange.zig --dep core -Mcells=src/cells/cells.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
