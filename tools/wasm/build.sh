#!/bin/sh
# tools/wasm/build.sh MODULE OUT - build one WebAssembly module of the JavaScript package.
#
# MODULE names a file of blood/capi, such as `mcp`, whose C half exports the module's functions, or a
# probe of tools/differential/probes, such as `probe_cores`, which no shipped module holds. Run it from
# anywhere. It needs the pinned `blood` (tools/toolchain.sh), `zig`, Clang 22 in BLOOD_CC,
# wasm-opt 133, and LLVM's tools in ZEPTOS_LLVM_BIN (/usr/lib/llvm-22/bin). ZEPTOS_RAW names a file that
# receives the linked module with its symbol names. `workspace-counted` is `workspace` with counted task
# ids, for the TypeScript suite alone.
#
# The program comes from a copy of the tree that keeps the module's own files of blood/capi, so
# Blood compiles nothing for another module. The copy only hints at each inline that the native
# build forces.
set -eu
[ $# -eq 2 ] || { sed -n '2,10s/^# \{0,1\}//p' "$0" >&2; exit 1; }
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=${tools%/tools/wasm}
module=${1%-counted}
from=$root/blood/capi
[ -f "$from/$module.c" ] || from=$root/tools/differential/probes
[ -f "$from/$module.c" ] || { echo "build: no module $module" >&2; exit 1; }
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
unset BLOOD_CPU

# The path stays the same between runs, so Blood's cache holds.
tree=${TMPDIR:-/tmp}/zeptos-wasm-$1
rm -rf "$tree"
mkdir "$tree"
work=$(mktemp -d "${TMPDIR:-/tmp}/zeptos-wasm.XXXXXX")
trap 'rm -rf "$work" "$tree"' EXIT
trap 'exit 130' INT TERM
cp -R "$root/workspace.blood" "$root/package.lock" "$root/blood" "$tree"
[ "$from" = "$root/blood/capi" ] || cp "$from"/* "$tree/blood/capi"
# A file belongs to the longest module that its name starts with, so `hand` leaves `hand_server` out.
# The probes share `probe.blood` and those that no probe owns.
for file in "$tree"/blood/capi/*.blood; do
  owner=${file##*/}
  owner=${owner%.blood}
  while [ ! -f "$tree/blood/capi/$owner.c" ]; do
    case $owner in *_*) owner=${owner%_*} ;; *) break ;; esac
  done
  case $owner in "$module" | package | probe | shim) ;; *) rm "$file" ;; esac
done
# A shell script that a C file embeds loses its comments and indentation.
for file in "$tree"/blood/capi/*.sh.inc; do
  sed -e 's/^ *//' -e '/^#/d' -e '/^$/d' "$file" >"$file.short"
  mv "$file.short" "$file"
done
if [ "$1" != "$module" ]; then
  file="$tree/blood/capi/$module.blood"
  grep -q '^const COUNTED_TASK_IDS: bool = false$' "$file" || { echo "build: $module counts nothing" >&2; exit 1; }
  sed 's/^const COUNTED_TASK_IDS: bool = false$/const COUNTED_TASK_IDS: bool = true/' "$file" >"$file.counted"
  mv "$file.counted" "$file"
fi
grep -rl --include='*.blood' '^ *@inline(always)$' "$tree" | while read -r file; do
  sed 's/^\( *\)@inline(always)$/\1@inline/' "$file" >"$file.hint"
  mv "$file.hint" "$file"
done

# Every function that the module's C file exports, and those of the macros it uses.
"${BLOOD_CC:-clang}" --target=wasm32-unknown-unknown -std=c23 -E "$tree/blood/capi/$module.c" |
  grep -oE 'export_name\("[a-z_]+"\)' | sed 's/.*"\(.*\)".*/\1/' | sort -u >"$work/exports"
for file in shim "$module"; do
  "${BLOOD_CC:-clang}" --target=wasm32-unknown-unknown -std=c23 -Oz -Wall -flto=full -mbulk-memory \
    -c "$tree/blood/capi/$file.c" -o "$work/$file.bc"
  echo "$work/$file.bc" >>"$work/extra"
done

export BLOOD_WASM_LD="$tree/wasm-ld" ZEPTOS_LINK_DIR="${ZEPTOS_LINK_DIR:-$work}"
export ZEPTOS_LINK_EXPORTS="$work/exports" ZEPTOS_LINK_EXTRA="$work/extra"
# One compiled linker serves every copy of the tree that holds the same source.
linker=/tmp/zeptos-link-$(sha256sum "$tools/link.zig" | cut -c1-16)
if [ ! -x "$linker" ]; then
  zig build-exe -OReleaseSafe --cache-dir "${ZIG_GLOBAL_CACHE_DIR:-${TMPDIR:-/tmp}/zeptos-zig}/link" "$tools/link.zig" -femit-bin="$work/linker"
  mv "$work/linker" "$linker"
fi
cp "$linker" "$BLOOD_WASM_LD"
"$BLOOD_WASM_LD" --self-test
(cd "$tree" && blood build blood/capi --release --emit cdylib --target wasm32-unknown-unknown \
  --opt z --strip-blame --lto full -o "$work/raw.wasm")
[ -z "${ZEPTOS_RAW:-}" ] || cp "$work/raw.wasm" "$ZEPTOS_RAW"

# The flags include the SIMD that Blood's std uses. The stack comes first, so no object lies in the
# lowest 1,024 bytes.
"${WASM_OPT:-wasm-opt}" --flatten --rereloop -Oz -Oz --converge --strip-debug --strip-producers \
  --enable-bulk-memory-opt --enable-call-indirect-overlong --enable-extended-const --enable-multivalue \
  --enable-mutable-globals --enable-nontrapping-float-to-int --enable-sign-ext --enable-simd \
  --reorder-functions --low-memory-unused "$work/raw.wasm" -o "$out"
