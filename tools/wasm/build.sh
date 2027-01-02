#!/bin/sh
# tools/wasm/build.sh MODULE OUT - build one WebAssembly module of the JavaScript package.
#
# MODULE names a file of src/capi, such as `mcp`, whose C half exports the module's functions, or a
# probe of tools/differential/probes, such as `probe_cores`, which no shipped module holds. Run it from
# anywhere. It needs the pinned `blood` (tools/toolchain.sh), `zig`, Clang 22 in BLOOD_CC,
# wasm-opt 133, and LLVM's tools in ZEPTOS_LLVM_BIN (/usr/lib/llvm-22/bin). ZEPTOS_RAW names a file that
# receives the linked module with its symbol names. `workspace-counted` is `workspace` with counted task
# ids, for the TypeScript suite alone. `engine-anthropic`, `-openai`, `-chat` and `-gemini` are the engine
# with one protocol family, for an embedder that needs no other.
#
# The program comes from a copy of the tree that keeps the module's own files of src/capi, so
# Blood compiles nothing for another module. The copy only hints at each inline that the native
# build forces.
set -eu
[ $# -eq 2 ] || { sed -n '2,11s/^# \{0,1\}//p' "$0" >&2; exit 1; }
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=${tools%/tools/wasm}
module=${1%%-*} variant=
case $1 in *-*) variant=${1#*-} ;; esac
from=$root/src/capi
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
cp -R "$root/workspace.blood" "$root/package.lock" "$root/src" "$tree"
# Blood reads the package file of every member of the workspace.
mkdir "$tree/tests"
cp -R "$root/tests/labs" "$tree/tests"
[ "$from" = "$root/src/capi" ] || cp "$from"/* "$tree/src/capi"
# A file belongs to the longest module that its name starts with, so `hand` leaves `hand_server` out.
# The probes share `probe.blood` and those that no probe owns.
for file in "$tree"/src/capi/*.blood; do
  owner=${file##*/}
  owner=${owner%.blood}
  while [ ! -f "$tree/src/capi/$owner.c" ]; do
    case $owner in *_*) owner=${owner%_*} ;; *) break ;; esac
  done
  case $owner in "$module" | package | probe | shim) ;; *) rm "$file" ;; esac
done
# A shell script that a C file embeds loses its comments and indentation.
for file in "$tree"/src/capi/*.sh.inc; do
  sed -e 's/^ *//' -e '/^#/d' -e '/^$/d' "$file" >"$file.short"
  mv "$file.short" "$file"
done
# change FILE FROM TO: changes the lines of a file that are FROM, of which it must have one.
change() {
  grep -q "^$2\$" "$1" || { echo "build: $module has no $variant" >&2; exit 1; }
  sed "s/^$2\$/$3/" "$1" >"$1.changed"
  mv "$1.changed" "$1"
}
case $module-$variant in
*-) ;;
workspace-counted) change "$tree/src/capi/workspace.blood" 'const COUNTED_TASK_IDS: bool = false' 'const COUNTED_TASK_IDS: bool = true' ;;
engine-anthropic | engine-openai | engine-chat | engine-gemini)
  kept=$(echo "$variant" | tr '[:lower:]' '[:upper:]')
  for family in ANTHROPIC OPENAI CHAT GEMINI; do
    [ "$family" = "$kept" ] || change "$tree/src/core/families/families.blood" "pub const $family: bool = true" "pub const $family: bool = false"
  done ;;
*) echo "build: $module has no $variant" >&2; exit 1 ;;
esac
grep -rl --include='*.blood' '^ *@inline(always)$' "$tree" | while read -r file; do
  sed 's/^\( *\)@inline(always)$/\1@inline/' "$file" >"$file.hint"
  mv "$file.hint" "$file"
done

# Every function that the module's C file exports, and those of the macros it uses.
"${BLOOD_CC:-clang}" --target=wasm32-unknown-unknown -std=c23 -E "$tree/src/capi/$module.c" |
  grep -oE 'export_name\("[a-z_]+"\)' | sed 's/.*"\(.*\)".*/\1/' | sort -u >"$work/exports"
for file in shim "$module"; do
  "${BLOOD_CC:-clang}" --target=wasm32-unknown-unknown -std=c23 -Oz -Wall -flto=full -mbulk-memory \
    -c "$tree/src/capi/$file.c" -o "$work/$file.bc"
  echo "$work/$file.bc" >>"$work/extra"
done

export BLOOD_WASM_LD="$tree/wasm-ld" ZEPTOS_LINK_DIR="${ZEPTOS_LINK_DIR:-$work}"
export ZEPTOS_LINK_EXPORTS="$work/exports" ZEPTOS_LINK_EXTRA="$work/extra"
# The heap a module starts with, which its part of a turn fits. JavaScriptCore takes about 1 ms to return
# the memory after it grew, and Blood's allocator grows it by a page at a time. Its garbage collector counts
# the whole memory, so a heap that stays empty only brings the next collection, of 2 ms, sooner.
case $1 in engine*) heap=1048576 ;; *) heap=131072 ;; esac
export ZEPTOS_LINK_HEAP=$heap
# One compiled linker serves every copy of the tree that holds the same source.
linker=/tmp/zeptos-link-$(sha256sum "$tools/link.zig" | cut -c1-16)
if [ ! -x "$linker" ]; then
  zig build-exe -OReleaseSafe --cache-dir "${ZIG_GLOBAL_CACHE_DIR:-${TMPDIR:-/tmp}/zeptos-zig}/link" "$tools/link.zig" -femit-bin="$work/linker"
  mv "$work/linker" "$linker"
fi
cp "$linker" "$BLOOD_WASM_LD"
"$BLOOD_WASM_LD" --self-test
(cd "$tree" && blood build src/capi --release --emit cdylib --target wasm32-unknown-unknown \
  --opt z --trap brief --lto full -o "$work/raw.wasm")
[ -z "${ZEPTOS_RAW:-}" ] || cp "$work/raw.wasm" "$ZEPTOS_RAW"

# The flags include the SIMD that Blood's std uses. The stack comes first, so no object lies in the
# lowest 1,024 bytes.
# Bun interprets a function until it is hot, and then the calling thread pays to have it compiled. The whole
# engine takes its small functions inline, which is 50 kB, so fewer of them get there. The request after a
# compaction then leaves 5% sooner. The other modules keep their size.
inline=
[ "$1" != engine ] || inline='--always-inline-max-function-size 20'
"${WASM_OPT:-wasm-opt}" --flatten --rereloop -Oz -Oz $inline --converge --strip-debug --strip-producers \
  --enable-bulk-memory-opt --enable-call-indirect-overlong --enable-extended-const --enable-multivalue \
  --enable-mutable-globals --enable-nontrapping-float-to-int --enable-sign-ext --enable-simd \
  --reorder-functions --low-memory-unused "$work/raw.wasm" -o "$out"
