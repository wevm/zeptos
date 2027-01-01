#!/bin/sh
# tools/reference.sh - build the Zig engine that the Blood port follows, and print its folder.
#
# The folder holds `src`, the frozen tree, and `zig-out/bin`, its programs and Wasm modules. It never
# changes, and a second run builds nothing. It needs Zig 0.17.1 and wasm-opt 133 (tools/ci/install.sh).
# ZEPTOS_REFERENCE names another folder than ~/.cache/zeptos-reference.
set -eu
commit=d8207ed606806fc83fb22cbf36174138b1590a02
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
out=${ZEPTOS_REFERENCE:-$HOME/.cache/zeptos-reference}
if [ "$(cat "$out/built" 2>/dev/null)" != "$commit" ]; then
  rm -rf "$out"
  mkdir -p "$out"
  git -C "$root" cat-file -e "$commit" 2>/dev/null || git -C "$root" fetch --quiet --depth 1 origin "$commit"
  git -C "$root" archive "$commit" | tar -x -C "$out"
  (cd "$out" && zig build install wasm workspace-wasm tree-wasm hand-wasm hand-server-wasm inbox-wasm \
    remote-wasm mcp-wasm claude-code-wasm voice-wasm -Dwasm-opt="${WASM_OPT:-$(command -v wasm-opt)}") >&2
  echo "$commit" >"$out/built"
fi
echo "$out"
