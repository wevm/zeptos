#!/bin/sh
# The check a planted bug in bindings/zig/host/login.zig must fail: the login sim over a fixed seed range.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The file imports its neighbors, so a copy sits in a copy of its directory.
cp -r bindings/zig/host "$out/host"
[ -z "${ZEPTOS_MUTANT:-}" ] || cp "$ZEPTOS_MUTANT" "$out/host/login.zig"
printf 'pub const anthropic = true;\npub const openai = true;\npub const chat = true;\npub const gemini = true;\n' > "$out/families.zig"
# A Debug build compiles in seconds where ReleaseSafe takes minutes, and keeps every safety check.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep login -Mroot=bindings/zig/sim/login.zig --dep core --dep engine -Mlogin="$out/host/login.zig" --dep core --dep families --dep cells -Mengine=src/engine.zig -Mcore=src/core/core.zig -Mfamilies="$out/families.zig" --dep core -Mcells=src/cells/cells.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
