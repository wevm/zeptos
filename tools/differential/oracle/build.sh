#!/bin/sh
# tools/differential/oracle/build.sh PROBE OUT [MODE] - build the Zig side of a probe, such as probe_cells.
#
# MODE is ReleaseSafe, where an assertion that fails shows as a trap, or ReleaseSmall, as the package's Wasm
# modules are built, for a measurement or where the Zig's own checks differ from what it ships.
set -eu
[ $# -ge 2 ] || { sed -n '2,5s/^# \{0,1\}//p' "$0" >&2; exit 1; }
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
cd "$(dirname "$0")/../../.."
zig=$(tools/reference.sh)/src
flags="-target wasm32-freestanding -O${3:-ReleaseSafe}"
families=$(mktemp -d "${TMPDIR:-/tmp}/zeptos-oracle.XXXXXX")
trap 'rm -rf "$families"' EXIT
echo 'pub const anthropic = true; pub const openai = true; pub const chat = true; pub const gemini = true;' >"$families/families.zig"
# Zig compiles only the modules that the probe imports.
# shellcheck disable=SC2086
zig build-exe $flags -fsingle-threaded -fstrip -fno-unwind-tables -fno-entry -rdynamic --stack 1048576 \
  --cache-dir "${ZIG_GLOBAL_CACHE_DIR:-${TMPDIR:-/tmp}/zeptos-zig}/oracle" \
  --dep cells --dep core --dep reply --dep schema --dep summary --dep transcript --dep wasm_heap \
  "-Mroot=tools/differential/oracle/$1.zig" \
  $flags --dep core "-Mcells=$zig/cells/cells.zig" $flags "-Mcore=$zig/core/core.zig" \
  $flags --dep core --dep families "-Mreply=$zig/reply.zig" $flags "-Mfamilies=$families/families.zig" \
  $flags "-Mschema=$zig/schema.zig" $flags --dep core "-Msummary=$zig/summary.zig" \
  $flags --dep core "-Mtranscript=$zig/transcript.zig" $flags "-Mwasm_heap=$zig/wasm_heap.zig" "-femit-bin=$out"
