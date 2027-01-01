#!/bin/sh
# tests/traces/library.sh TARGET OUT - build the C library whose engine records what it feeds its cores, for `zig build traces`.
#
# TARGET is one of tools/library.sh, which builds a copy of the tree that has the files of this folder too. The shipped library holds
# none of them.
set -eu
[ $# -eq 2 ] || { sed -n '2,5s/^# \{0,1\}//p' "$0" >&2; exit 1; }
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=${here%/tests/traces}
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
# The path stays the same between runs, so Blood's cache holds.
tree=${TMPDIR:-/tmp}/zeptos-traced-$(printf %s "$root" | cksum | cut -d' ' -f1)
rm -rf "$tree"
mkdir "$tree"
trap 'rm -rf "$tree"' EXIT
trap 'exit 130' INT TERM
cp -R "$root/workspace.blood" "$root/package.lock" "$root/src" "$root/tools" "$tree"
# Blood reads the package file of every member of the workspace.
mkdir "$tree/tests"
cp -R "$root/tests/labs" "$tree/tests"
cp "$here/trace.blood" "$tree/src/engine/trace.blood"
cp "$here"/engine_trace.* "$tree/src/capi"
# The trace spec judges what a core receives, so no assertion of the engine may stop a run before it.
for file in "$tree"/src/engine/*.blood; do
  sed '/^ *assert false$/b
/^ *assert /d' "$file" >"$tree/plain"
  mv "$tree/plain" "$file"
done
"$tree/tools/library.sh" "$1" "$out" || { echo "library: blood does not build" >&2; exit 1; }
