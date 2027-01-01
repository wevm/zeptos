#!/bin/sh
# tools/library.sh TARGET OUT - build the C library that the Zig and Swift bindings link.
#
# TARGET is one of:
#
#   x86_64-linux-gnu    x86_64-linux-musl    macos-arm64    ios-arm64
#   aarch64-linux-gnu   aarch64-linux-musl   macos-x86_64   ios-arm64-simulator
#
# Run it from anywhere, on Linux or a Mac. It needs the pinned `blood` (tools/toolchain.sh), `zig`, whose C
# headers stand in for Apple's SDK, and LLVM 22's tools in ZEPTOS_LLVM_BIN (/usr/lib/llvm-22/bin).
# ZEPTOS_SYMBOLS=1 keeps the line tables of a Linux library. ZEPTOS_TRACES=1 builds the traced engine of
# `zig build traces`, from a copy of the tree with tests/traces/blood laid over it.
set -eu
[ $# -eq 2 ] || { sed -n '2,14s/^# \{0,1\}//p' "$0" >&2; exit 1; }
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=${tools%/tools}
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
bin=${ZEPTOS_LLVM_BIN:-/usr/lib/llvm-22/bin}
ZEPTOS_CLANG=$bin/clang ZEPTOS_AR=$bin/llvm-ar
export ZEPTOS_CLANG ZEPTOS_AR

# `target` is Blood's name, and `triple` Clang's for the C files.
case $1 in
x86_64-linux-gnu | aarch64-linux-gnu | x86_64-linux-musl | aarch64-linux-musl)
  format=elf target=${1%%-*}-unknown-linux-${1##*-} triple=$1 ;;
macos-x86_64) format=macho target=macos-x64 triple=x86_64-apple-macosx14.0.0 ;;
macos-arm64) format=macho target=macos-arm64 triple=arm64-apple-macosx14.0.0 ;;
ios-arm64) format=macho target=ios-arm64 triple=arm64-apple-ios17.0.0 ;;
ios-arm64-simulator) format=macho target=ios-sim-arm64 triple=arm64-apple-ios17.0.0-simulator ;;
*) echo "library: no target $1" >&2; exit 1 ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/zeptos-library.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
mkdir "$work/objects" "$work/c"
if [ -n "${ZEPTOS_TRACES:-}" ]; then
  # The path stays the same between runs, so Blood's cache holds.
  tree=${TMPDIR:-/tmp}/zeptos-traced-$(printf %s "$root" | cksum | cut -d' ' -f1)
  rm -rf "$tree"
  mkdir "$tree"
  trap 'rm -rf "$work" "$tree"' EXIT
  cp -R "$root/workspace.blood" "$root/package.lock" "$root/blood" "$tree"
  cp "$root/tests/traces/blood/trace.blood" "$tree/blood/engine"
  cp "$root"/tests/traces/blood/engine_trace.* "$tree/blood/capi"
  # The trace spec judges what a core receives, so no assertion of the engine may stop a run before it.
  sed -i.bak '/^ *assert false$/b
/^ *assert /d' "$tree"/blood/engine/*.blood
  rm "$tree"/blood/engine/*.bak
  root=$tree
fi
headers=$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')/libc/include
# A library runs on every processor of its architecture.
export BLOOD_CPU=generic
set -- -std=gnu23 -O2 -fdata-sections -ffunction-sections -Wall

if [ $format = elf ]; then
  arch=${target%%-*}
  if [ "${target##*-}" = gnu ] && [ "$(uname -sm)" != "Linux $arch" ]; then
    # Blood compiles the C of its packages with this system's headers, which serve one processor.
    mkdir "$work/cc"
    {
      echo '#!/bin/sh'
      echo "exec $ZEPTOS_CLANG -Wno-unused-command-line-argument -D__GLIBC_MINOR__=17 \\"
      for name in "$arch-linux-gnu" generic-glibc "$arch-linux-any" any-linux-any; do
        echo "  -isystem '$headers/$name' \\"
      done
      echo '  "$@"'
    } >"$work/cc/clang"
    chmod +x "$work/cc/clang"
    export BLOOD_CC="$work/cc/clang"
  elif [ "${target##*-}" = musl ] && [ -z "${BLOOD_MUSL_SYSROOT:-}" ]; then
    "$tools/link/musl" "$triple" "$work/musl"
    export BLOOD_MUSL_SYSROOT="$work/musl"
  fi
  lines=--strip-blame
  [ -z "${ZEPTOS_SYMBOLS:-}" ] || lines=--symbols
  (cd "$root" && blood build blood/capi --release $lines --emit staticlib --rt-prefix zeptos --target "$target" -o "$work/blood.a") ||
    { echo "library: blood does not build" >&2; exit 1; }
  compile() { zig cc -target "$triple" -mcpu=baseline -fPIC -fno-sanitize=all "$@"; }
else
  # Blood links for Apple systems with the programs of a Mac, and the iOS SDK it asks for supplies no file. Each
  # object is complete before that link, so the wrapper keeps them. It also changes the versions of the target,
  # which Blood's cache does not see, and names Zig's headers, in whose place Clang would read this system's.
  export BLOOD_CC="$tools/link/clang"
  export ZEPTOS_OBJECTS="$work/apple" ZEPTOS_TRIPLE="$triple" BLOOD_CACHE_DIR="$work/cache"
  export BLOOD_IOS_SDK="$work/sdk" BLOOD_IOS_SIMULATOR_SDK="$work/sdk" ZEPTOS_HEADERS="$headers/any-darwin-any"
  mkdir -p "$work/apple" "$work/sdk/usr/include"
  # Blood refuses a static library for an Intel Mac and a shared one for iOS.
  case $target in macos-x64) emit=cdylib ;; *) emit=staticlib ;; esac
  echo '{"CanonicalName":"iphoneos17.4","Version":"17.4","MaximumDeploymentTarget":"17.4.99"}' >"$work/sdk/SDKSettings.json"
  (cd "$root" && blood build blood/capi --release --strip-blame --lto off --emit $emit --rt-prefix zeptos --target "$target" -o "$work/linked") >"$work/log" 2>&1 ||
    grep -Eq 'native link failed|codesign' "$work/log" || { cat "$work/log" >&2; exit 1; }
  "$ZEPTOS_AR" rcsD "$work/blood.a" "$work"/apple/*
  # Blood renames its runtime for `--rt-prefix` in the link that the archive replaces.
  set -- "$@" -Dzeptos_last_trap_code=blood_last_trap_code -Dzeptos_last_trap_msg=blood_last_trap_msg -isystem "$headers/any-darwin-any"
  compile() { "$ZEPTOS_CLANG" --target="$triple" "$@"; }
fi
for file in "$root"/blood/capi/*.c; do
  name=${file##*/}
  case $name in probe_*) ;; *) compile "$@" -c "$file" -o "$work/c/c_${name%.c}.o" ;; esac
done

(cd "$work/objects" && "$ZEPTOS_AR" x "$work/blood.a")
[ "$(ls "$work/objects" | wc -l)" -eq "$("$ZEPTOS_AR" t "$work/blood.a" | wc -l)" ] || { echo "library: two objects share a name" >&2; exit 1; }

# Only what the C files define keeps its name, so a program can link a second library that Blood built.
names() { "$bin/llvm-nm" "$@" --extern-only --just-symbol-name 2>/dev/null | sed '/:$/d; /^$/d' | sort -u; }
names "$work"/c/* --defined-only | grep -vE '^_?zeptos_blood_' >"$work/kept"
mv "$work"/c/* "$work/objects"
names "$work"/objects/* --defined-only >"$work/defined"
names "$work"/objects/* --undefined-only >"$work/undefined"
if comm -23 "$work/undefined" "$work/defined" | grep -E '^_*(\.|blood[$_]|zeptos)' | grep -vE '^_?blood_(rt_scope_unwind|restore_abnormal_exit(_async)?)$' >"$work/missing"; then
  echo "library: it lacks symbols of its own:" >&2
  head "$work/missing" >&2
  exit 1
fi
comm -23 "$work/defined" "$work/kept" | sed 's/.*/& zeptoscore.&/' >"$work/names"
strip=--strip-debug
[ -z "${ZEPTOS_SYMBOLS:-}" ] || strip=--enable-deterministic-archives
for object in "$work"/objects/*; do "$bin/llvm-objcopy" $strip --redefine-syms="$work/names" "$object"; done
rm -f "$out"
"$ZEPTOS_AR" rcsD "$out" "$work"/objects/*
