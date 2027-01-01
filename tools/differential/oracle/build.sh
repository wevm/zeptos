#!/bin/sh
# tools/differential/oracle/build.sh NAME OUT [MODE] - build tools/differential/oracle/NAME.zig, the
# Zig side of the differential calls of `probe_NAME`, with the flags of the package's Wasm modules.
# MODE is ReleaseSmall, or ReleaseSafe to have each assertion of the Zig checked.
set -eu
[ $# -ge 2 ] || { sed -n '2,4s/^# \{0,1\}//p' "$0" >&2; exit 1; }
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
cd "$(dirname "$0")/../../.."
flags="-target wasm32-freestanding -O${3:-ReleaseSmall}"
families=$(mktemp -d "${TMPDIR:-/tmp}/zeptos-oracle.XXXXXX")
trap 'rm -rf "$families"' EXIT
echo 'pub const anthropic = true; pub const openai = true; pub const chat = true; pub const gemini = true;' >"$families/families.zig"
set -- "-Mroot=tools/differential/oracle/$1.zig" "$1"
case $2 in
  reply)
    engine="--dep reply --dep summary --dep transcript"
    parts="$flags --dep core --dep families -Mreply=src/reply.zig $flags --dep core
      -Msummary=src/summary.zig $flags --dep core -Mtranscript=src/transcript.zig
      $flags -Mfamilies=$families/families.zig"
    ;;
  schema) engine="--dep schema" parts="$flags -Mschema=src/schema.zig" ;;
  *) engine='' parts='' ;;
esac
# shellcheck disable=SC2086
zig build-exe $flags -fsingle-threaded -fstrip -fno-unwind-tables -fno-entry -rdynamic --stack 1048576 \
  --dep core --dep wasm_heap $engine "$1" $parts \
  $flags -Mcore=src/core/core.zig $flags -Mwasm_heap=src/wasm_heap.zig "-femit-bin=$out"
