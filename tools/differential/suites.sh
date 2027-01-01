#!/bin/sh
# tools/differential/suites.sh KIND DIR ... - run the differential suites of this folder against the Zig engine.
#
#   oracle DIR                     build Zig's module of each suite into DIR, from tools/reference.sh
#   calls DIR COUNT SEED SUITE...  build the port's module of each suite, and compare COUNT calls
#   plants DIR SHARD SUITE...      plant every Nth bug of each suite from the Ith, with SHARD as I/N
#
# SUITE names a file here, such as `mcp` or `probe_cells`. `engine` takes COUNT sessions in place of calls.
# The environment is that of tools/built.sh, and the oracle alone needs Zig's sources.
set -eu
usage() { sed -n '2,9s/^# \{0,1\}//p' "$0" >&2; exit 1; }
[ $# -ge 2 ] || usage
cd "$(dirname "$0")/../.."
kind=$1
mkdir -p "$2"
dir=$(cd "$2" && pwd)
shift 2
case $kind in
oracle)
  from=$(tools/reference.sh)/zig-out/bin
  cp "$from/zeptos.wasm" "$dir/engine.wasm"
  for suite in claude_code hand hand_server inbox mcp remote tree voice workspace; do
    cp "$from/zeptos-$(echo $suite | tr _ -).wasm" "$dir/$suite.wasm"
  done
  for suite in probe_cells probe_claude probe_codex probe_cores; do tools/differential/oracle/build.sh $suite "$dir/$suite.wasm"; done
  # These probes give damaged input, on which Zig's own checks trap where the released modules go on.
  for suite in probe_protocol probe_reply probe_schema; do tools/differential/oracle/build.sh $suite "$dir/$suite.wasm" ReleaseSmall; done
  ;;
calls)
  [ $# -ge 3 ] || usage
  count=$1 seed=$2
  shift 2
  work=$(mktemp -d "${TMPDIR:-/tmp}/zeptos-suites.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  for suite; do
    echo "== $suite"
    case $suite in
    probe_*) tools/wasm/build.sh "$suite" "$work/$suite.wasm" ;;
    *) tools/built.sh wasm "$suite" "$work/$suite.wasm" ;;
    esac
    case $suite in
    engine) node tools/differential/sessions.ts "$dir/engine.wasm" "$work/engine.wasm" "$count" "$seed" ;;
    *) node tools/differential/main.ts "$suite" "$dir/$suite.wasm" "$work/$suite.wasm" "$count" "$seed" ;;
    esac
  done
  ;;
plants)
  [ $# -ge 2 ] || usage
  shard=$1
  shift
  for suite; do
    echo "== $suite"
    case $suite in
    engine) ZEPTOS_ORACLE=$dir/engine.wasm node tools/differential/engine-plants.ts "--shard=$shard" ;;
    *) node tools/differential/plant.ts "$suite" "$dir/$suite.wasm" "$shard" ;;
    esac
  done
  ;;
*) usage ;;
esac
