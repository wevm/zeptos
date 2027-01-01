#!/bin/sh
# tools/differential/oracle/build.sh NAME OUT - build the Zig oracle tools/differential/oracle/NAME.zig
#
# The flags are those of the Wasm modules in build.zig, except that the module keeps its assertions, so
# a broken precondition traps on both sides.
set -eu
[ $# -eq 2 ] || { sed -n '2,5s/^# \{0,1\}//p' "$0" >&2; exit 1; }
root=$(CDPATH='' cd "$(dirname "$0")/../../.." && pwd)
zig build-exe -target wasm32-freestanding -OReleaseSafe -fsingle-threaded -fstrip -fno-unwind-tables \
  -fno-entry -rdynamic --stack 1048576 --cache-dir "${TMPDIR:-/tmp}/zeptos-oracle" -femit-bin="$2" \
  --dep core --dep wasm_heap -Mroot="$root/tools/differential/oracle/$1.zig" \
  -target wasm32-freestanding -OReleaseSafe -Mcore="$root/src/core/core.zig" \
  -target wasm32-freestanding -OReleaseSafe -Mwasm_heap="$root/src/wasm_heap.zig"
