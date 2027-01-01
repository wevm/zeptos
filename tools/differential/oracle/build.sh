#!/bin/sh
# tools/differential/oracle/build.sh PROBE OUT - build the Zig side of a probe, such as probe_claude.
# ZEPTOS_OPTIMIZE selects the mode: safe by default, so a broken assertion shows as a trap, or `small`
# for a measurement.
set -eu
[ $# -eq 2 ] || { sed -n '2,4s/^# \{0,1\}//p' "$0" >&2; exit 1; }
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
src=${here%/tools/differential/oracle}/src
case ${ZEPTOS_OPTIMIZE:-safe} in safe) mode=ReleaseSafe ;; *) mode=ReleaseSmall ;; esac
zig build-exe -target wasm32-freestanding "-O$mode" -fno-entry -rdynamic -fstrip -fsingle-threaded \
  --stack 262144 --cache-dir "${ZIG_GLOBAL_CACHE_DIR:-${TMPDIR:-/tmp}/zeptos-zig}/probe" \
  --dep core --dep cells --dep wasm_heap "-Mroot=$here/$1.zig" "-Mcore=$src/core/core.zig" \
  --dep core "-Mcells=$src/cells/cells.zig" "-Mwasm_heap=$src/wasm_heap.zig" "-femit-bin=$2"
