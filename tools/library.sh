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
# ZEPTOS_SYMBOLS=1 keeps the line tables of a Linux library. ZEPTOS_ALLOCATOR=PREFIX makes the library call
# PREFIX_malloc and the like, whose weak defaults a test replaces, in place of malloc. ZEPTOS_FAMILIES names
# the protocol families of a library that has fewer than all: anthropic, openai, chat and gemini.
set -eu
[ $# -eq 2 ] || { sed -n '2,15s/^# \{0,1\}//p' "$0" >&2; exit 1; }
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
if [ -n "${ZEPTOS_FAMILIES:-}" ]; then
  # The path stays the same between runs, so Blood's cache holds.
  tree=${TMPDIR:-/tmp}/zeptos-families-$(echo "$root $1 $ZEPTOS_FAMILIES" | cksum | cut -d' ' -f1)
  rm -rf "$tree"
  mkdir "$tree"
  trap 'rm -rf "$work" "$tree"' EXIT
  cp -R "$root/workspace.blood" "$root/package.lock" "$root/src" "$tree"
  # Blood reads the package file of every member of the workspace.
  mkdir "$tree/tests"
  cp -R "$root/tests/labs" "$tree/tests"
  root=$tree
  constants=$tree/src/core/families/families.blood
  for family in anthropic openai chat gemini; do
    case " $ZEPTOS_FAMILIES " in *" $family "*) continue ;; esac
    line="pub const $(echo "$family" | tr '[:lower:]' '[:upper:]'): bool ="
    grep -q "^$line true\$" "$constants" || { echo "library: no family $family" >&2; exit 1; }
    sed "s/^$line true\$/$line false/" "$constants" >"$work/families"
    mv "$work/families" "$constants"
  done
fi
headers=$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')/libc/include
# A library runs on every processor of its architecture. `--opt z` takes 43% off the library for x64 and costs
# no metric of `zig build metrics` more than 3%, since a turn waits for the model, the host and the tools.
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
  lines="--trap brief"
  [ -z "${ZEPTOS_SYMBOLS:-}" ] || lines=--symbols
  (cd "$root" && blood build src/capi --release --opt z $lines --emit staticlib --rt-prefix zeptos --target "$target" -o "$work/blood.a")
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
  (cd "$root" && blood build src/capi --release --opt z --trap brief --lto off --emit $emit --rt-prefix zeptos --target "$target" -o "$work/linked") >"$work/log" 2>&1 ||
    grep -Eq 'native link failed|codesign' "$work/log" || { cat "$work/log" >&2; exit 1; }
  "$ZEPTOS_AR" rcsD "$work/blood.a" "$work"/apple/*
  # Blood renames its runtime for `--rt-prefix` in the link that the archive replaces.
  set -- "$@" -Dzeptos_last_trap_code=blood_last_trap_code -Dzeptos_last_trap_msg=blood_last_trap_msg -isystem "$headers/any-darwin-any"
  compile() { "$ZEPTOS_CLANG" --target="$triple" "$@"; }
fi
for file in "$root"/src/capi/*.c; do
  name=${file##*/}
  compile "$@" -c "$file" -o "$work/c/c_${name%.c}.o"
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
if [ $format = elf ]; then
  comm -23 "$work/defined" "$work/kept" | sed 's/.*/& zeptoscore.&/' >"$work/names"
else
  # A linker leaves a name that starts with `l` out of the program. Zig's keeps every other name of an archive, also in a
  # stripped program, and the 29,000 of this library and Zembed's took 1.1 MB of `zeptos`.
  "$bin/llvm-nm" "$work"/objects/* --defined-only --just-symbol-name 2>/dev/null | sed '/:$/d; /^$/d; /^[lL]/d' | sort -u >"$work/all"
  comm -23 "$work/all" "$work/kept" >"$work/renamed"
  # Apple's linker drops such a name from a section of texts, also when another object takes it.
  "$bin/llvm-nm" -m "$work"/objects/* 2>/dev/null | sed -n '/non-external/d; s/.*(__TEXT,__cstring) .*external //p' | sort -u >"$work/texts"
  comm -23 "$work/renamed" "$work/texts" | sed 's/.*/& l_zeptoscore.&/' >"$work/names"
  comm -12 "$work/renamed" "$work/texts" | sed 's/.*/& zeptoscore.&/' >>"$work/names"
fi
# Blood's crash report finds the program at the start of its `__TEXT`. For that symbol, Zig 0.17.1's linker adds a
# second `__TEXT` segment, and no Mac starts the program. Both linkers place this one at the same address.
[ $format = elf ] || echo 'segment$start$__TEXT ___dso_handle' >>"$work/names"
if [ -n "${ZEPTOS_ALLOCATOR:-}" ]; then
  lead=
  [ $format = elf ] || lead=_
  for name in malloc calloc realloc posix_memalign; do echo "$lead$name $lead${ZEPTOS_ALLOCATOR}_$name"; done >>"$work/names"
  {
    echo '#include <stdlib.h>'
    echo '#define WEAK __attribute__((weak))'
    echo "WEAK void *${ZEPTOS_ALLOCATOR}_malloc(size_t size) { return malloc(size); }"
    echo "WEAK void *${ZEPTOS_ALLOCATOR}_calloc(size_t count, size_t size) { return calloc(count, size); }"
    echo "WEAK void *${ZEPTOS_ALLOCATOR}_realloc(void *at, size_t size) { return realloc(at, size); }"
    echo "WEAK int ${ZEPTOS_ALLOCATOR}_posix_memalign(void **at, size_t alignment, size_t size) { return posix_memalign(at, alignment, size); }"
  } >"$work/allocator.c"
  compile "$@" -c "$work/allocator.c" -o "$work/allocator.o"
fi
if [ $target = macos-arm64 ]; then
  compile "$@" -c "$tools/link/late.S" -o "$work/late.o"
  sed -n 's/^late \(.*\)/_\1 l_zeptoscore.late._\1/p' "$tools/link/late.S" >>"$work/names"
fi
strip=--strip-debug
[ -z "${ZEPTOS_SYMBOLS:-}" ] || strip=--enable-deterministic-archives
for object in "$work"/objects/*; do "$bin/llvm-objcopy" $strip --redefine-syms="$work/names" "$object"; done
for object in allocator late; do [ ! -f "$work/$object.o" ] || mv "$work/$object.o" "$work/objects"; done
rm -f "$out"
"$ZEPTOS_AR" rcsD "$out" "$work"/objects/*
