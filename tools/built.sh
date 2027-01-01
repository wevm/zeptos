#!/bin/sh
# tools/built.sh KIND NAME OUT - build what a host links, once per version of the sources, and copy it to OUT.
#
#   library TARGET[+FAMILY...] OUT   the C library for a target of tools/library.sh, with every protocol family
#                                    or the named ones
#   swept TARGET OUT                 the C library whose allocations a test fails (ZEPTOS_ALLOCATOR of
#                                    tools/library.sh)
#   wasm MODULE OUT                  a module of tools/wasm/build.sh
#
# The results stay in blood-out/KEY, where KEY is a hash of the sources, the scripts and the compiler. So a
# changed source never finds an older result, and the newest KEY alone stays on disk. Two calls for one result
# build it once. ZEPTOS_BUILT_KEY names the KEY of results that another machine built, as CI's jobs share them.
set -eu
[ $# -eq 3 ] || { sed -n '2,12s/^# \{0,1\}//p' "$0" >&2; exit 1; }
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
kind=$1 name=$2
case $3 in /*) out=$3 ;; *) out=$PWD/$3 ;; esac
cd "$root"
mkdir -p blood-out
# A test is no source of these results, and neither are the Zig tools beside the scripts.
key=${ZEPTOS_BUILT_KEY:-}
[ -n "$key" ] || key=$({
  blood --version
  zig version
  echo "${ZEPTOS_ALLOCATOR:-} ${ZEPTOS_SYMBOLS:-}"
  find src workspace.blood package.lock tools/library.sh tools/link tools/wasm -type f ! -name '*_tests.blood' -exec cksum {} + | LC_ALL=C sort -k 3
} | cksum | tr -d ' ')
store=blood-out/$key
file=$store/$kind-$name
lock() { if command -v flock >/dev/null; then flock "$@"; else lockf -k "$@"; fi; }
if [ "${ZEPTOS_BUILT:-}" != "$file" ]; then
  if [ ! -f "$file" ]; then
    command -v blood >/dev/null || { echo "built: $store lacks $kind-$name, and no compiler is on PATH (tools/toolchain.sh)" >&2; exit 1; }
    mkdir -p "$store"
    for old in blood-out/*; do case $old in "$store" | *.lock) ;; *) rm -rf "$old" ;; esac; done
    ZEPTOS_BUILT=$file lock "blood-out/$kind-$name.lock" "$0" "$kind" "$name" "$out" >&2
  fi
  cp "$file" "$out"
  exit 0
fi
# Another call may have built it while this one waited.
[ ! -f "$file" ] || exit 0
case $kind in
library) ZEPTOS_FAMILIES=$(echo "${name#"${name%%+*}"}" | tr '+' ' ') tools/library.sh "${name%%+*}" "$file.partial" ;;
swept) ZEPTOS_ALLOCATOR=zeptos_test tools/library.sh "$name" "$file.partial" ;;
wasm) tools/wasm/build.sh "$name" "$file.partial" ;;
*) echo "built: no kind $kind" >&2; exit 1 ;;
esac
mv "$file.partial" "$file"
