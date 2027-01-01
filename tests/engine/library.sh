#!/bin/sh
# tests/engine/library.sh TARGET OUT - build the C library with what tests/engine/engine.zig reads of the engine.
#
# TARGET is one of tools/library.sh, which builds a copy of the tree that has the files of this folder too. The shipped library holds
# none of them.
set -eu
[ $# -eq 2 ] || { sed -n '2,5s/^# \{0,1\}//p' "$0" >&2; exit 1; }
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=${here%/tests/engine}
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
tree=$(mktemp -d "${TMPDIR:-/tmp}/zeptos-engine-tests.XXXXXX")
trap 'rm -rf "$tree"' EXIT
trap 'exit 130' INT TERM
cp -R "$root/workspace.blood" "$root/package.lock" "$root/src" "$root/tools" "$tree"
# Blood reads the package file of every member of the workspace.
mkdir "$tree/tests"
cp -R "$root/tests/labs" "$tree/tests"
cp "$here/internals.blood" "$tree/src/engine/internals.blood"
# tools/library.sh leaves out each probe_*.c.
cp "$here/chat.blood" "$tree/src/capi/engine_chat.blood"
for half in blood c; do cp "$here/probe_engine.$half" "$tree/src/capi/engine_internals.$half"; done
"$tree/tools/library.sh" "$1" "$out"
