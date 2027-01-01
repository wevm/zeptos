#!/bin/sh
# The check a planted bug in src/core/offload.sh must fail: the offload sim over a fixed seed range.
# tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The core embeds the script, so a copy sits in a copy of its directory.
cp -r src/core "$out/core"
cp "${ZEPTOS_MUTANT:-src/core/offload.sh}" "$out/core/offload.sh"
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -lc -O Debug --cache-dir "$out/cache" --dep core -Mroot=bindings/zig/sim/offload.zig -Mcore="$out/core/core.zig" -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
