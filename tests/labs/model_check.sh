#!/bin/sh
# The check a planted bug in a core must fail: the differential test of the core against the
# executable model in its Lean proof. tools/mutate.zig sets ZEPTOS_MUTANT to the patched copy.
# Exit 3 marks a mutant that does not build.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <lean> <packet> <core.zig> <file.lean>.
set -eu
zig=$1 lean=$2 name=$3 core=${ZEPTOS_MUTANT:-$4} proof=$5
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# The core's directory, since a core may import the files beside it.
mkdir "$out/core"
cp "$(dirname "$4")"/*.zig "$out/core"
cp "$core" "$out/core/$(basename "$4")"
"$zig" build-exe --dep "$name" --dep lean "-Mroot=tests/labs/${name}_model_lab.zig" --dep core "-M$name=$out/core/$(basename "$4")" -Mcore=bindings/zig/core/core.zig -Mlean=tools/lean.zig "-femit-bin=$out/lab" >/dev/null 2>&1 || exit 3
"$out/lab" "$lean" "$proof" >/dev/null 2>&1
