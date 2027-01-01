#!/bin/sh
# tests/labs/build.sh OUT - build the labs of the proof packets as one program.
#
# It needs the pinned `blood` (tools/toolchain.sh). tests/labs/main/main.blood lists what the program runs.
set -eu
[ $# -eq 1 ] || { sed -n '2,4s/^# \{0,1\}//p' "$0" >&2; exit 1; }
case $1 in /*) out=$1 ;; *) out=$PWD/$1 ;; esac
cd "$(dirname "$0")/../.."
blood build labs.main --release -o "$out"
