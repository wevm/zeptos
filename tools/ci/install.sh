#!/bin/sh
# Bootstrap for CI and orbs (AGENTS.md: a shell script only before a Zig binary exists). Installs the
# pinned Zig and Binaryen's wasm-opt, each checked by sha256, into DIR, and prints their paths for
# $GITHUB_ENV. --tla adds tla2tools.jar, and --lean adds Lean 4. --llvm adds LLVM 22 from the system's
# packages, which Blood compiles and links with. tools/toolchain.sh installs Blood itself.
# Usage: install.sh DIR [--tla] [--lean] [--llvm]
set -eu
dest=$1
shift
tla= lean= llvm=
for flag; do
  case $flag in
  --tla) tla=1 ;;
  --lean) lean=1 ;;
  --llvm) llvm=1 ;;
  *) echo "install: no flag $flag" >&2; exit 1 ;;
  esac
done
mkdir -p "$dest"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) zig_name=zig-x86_64-linux-0.17.1 zig_sha=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
    binaryen_name=binaryen-version_133-x86_64-linux binaryen_sha=2dc9c7813f5375db93d96ead4b78222fcc3e2677bbb832297af4797782a37489
    lean_name=lean-4.36.0-linux lean_sha=2b7ab1ed8b92d2e6abfaf41344823b510064dbc9c0260cac73eb496ab2dea6eb ;;
  Linux-aarch64) zig_name=zig-aarch64-linux-0.17.1 zig_sha=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
    binaryen_name=binaryen-version_133-aarch64-linux binaryen_sha=89c07ea56faf38d0fbecf36ca8ec0721756716185f265b568e133d427f299bf8
    lean_name=lean-4.36.0-linux_aarch64 lean_sha=35471998152191ef809418ce5bf61f8fc5f209e5e3be05b48bdc4949fdb3e726 ;;
  Darwin-arm64) zig_name=zig-aarch64-macos-0.17.1 zig_sha=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d
    binaryen_name=binaryen-version_133-arm64-macos binaryen_sha=ad66da82ac13f163e424b1643f16c6dfcccc98b5966296b43e52d3cab04f84a8
    lean_name= lean_sha= ;;
  *) echo "no pinned Zig for $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
sum() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# ziglang.org asks CI to use its community mirrors (ziglang.org/download/community-mirrors.txt), and
# has served 50 kB/s. A mirror that is slow, down, or fails the sha256 leaves the next one to try.
for zig_url in https://zig.chainsafe.dev https://zig.squirl.dev https://pkg.earth/zig \
  https://pkg.hexops.org/zig https://zig.vortan.dev/zig https://ziglang.org/download/0.17.1; do
  slow="--speed-limit 1000000 --speed-time 10"
  case "$zig_url" in https://ziglang.org/*) slow= ;; esac
  # shellcheck disable=SC2086
  curl -fsSL --connect-timeout 10 $slow -o "$dest/zig.tar.xz" "$zig_url/$zig_name.tar.xz?source=github-wevm-zeptos" || continue
  [ "$(sum "$dest/zig.tar.xz")" != "$zig_sha" ] || break
  echo "$zig_url sent another $zig_name" >&2
done
[ "$(sum "$dest/zig.tar.xz")" = "$zig_sha" ] || { echo "zig sha256 mismatch" >&2; exit 1; }
tar -xJf "$dest/zig.tar.xz" -C "$dest"
curl -fsSL --retry 3 --retry-all-errors -o "$dest/binaryen.tar.gz" "https://github.com/WebAssembly/binaryen/releases/download/version_133/$binaryen_name.tar.gz"
[ "$(sum "$dest/binaryen.tar.gz")" = "$binaryen_sha" ] || { echo "binaryen sha256 mismatch" >&2; exit 1; }
tar -xzf "$dest/binaryen.tar.gz" -C "$dest"
# The paths come before the jar, so a jar refused by its sha256 leaves Zig and wasm-opt in place.
echo "ZIG=$dest/$zig_name/zig"
echo "WASM_OPT=$dest/binaryen-version_133/bin/wasm-opt"
if [ -n "$llvm" ] && [ "$(uname -s)" = Darwin ]; then
  brew install --quiet llvm@22 lld@22 >&2
  bin=$(brew --prefix llvm@22)/bin
  lld=$(brew --prefix lld@22)/bin
  echo "ZEPTOS_LLVM_BIN=$bin"
  echo "BLOOD_CC=$bin/clang"
  echo "BLOOD_WASM_LD=$lld/wasm-ld"
  # tools/zembed.sh runs Zembed's own scripts, which name each tool.
  echo "ZEMBED_CLANG=$bin/clang"
  echo "ZEMBED_LD=$lld/ld.lld"
  for tool in AR:ar NM:nm OBJCOPY:objcopy READELF:readelf; do echo "ZEMBED_${tool%:*}=$bin/llvm-${tool#*:}"; done
elif [ -n "$llvm" ]; then
  if [ ! -x /usr/bin/clang-22 ] || [ ! -x /usr/lib/llvm-22/bin/wasm-ld ]; then
    codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
    curl -fsSL --retry 6 --retry-all-errors https://apt.llvm.org/llvm-snapshot.gpg.key |
      sudo tee /etc/apt/trusted.gpg.d/llvm.asc >/dev/null
    echo "deb https://apt.llvm.org/$codename/ llvm-toolchain-$codename-22 main" |
      sudo tee /etc/apt/sources.list.d/llvm.list >/dev/null
    # A runner's other third-party lists can fail the update.
    [ -z "${CI:-}" ] || sudo find /etc/apt/sources.list.d -type f ! -name ubuntu.sources ! -name llvm.list -delete
    "$(dirname "$0")/apt.sh" clang-22 lld-22 llvm-22 musl-dev >&2
  fi
  echo "BLOOD_CC=/usr/bin/clang-22"
  echo "BLOOD_WASM_LD=/usr/lib/llvm-22/bin/wasm-ld"
fi
if [ -n "$lean" ]; then
  [ -n "$lean_name" ] || { echo "no pinned Lean for $(uname -s)-$(uname -m)" >&2; exit 1; }
  curl -fsSL --retry 3 --retry-all-errors -o "$dest/lean.tar.zst" "https://github.com/leanprover/lean4/releases/download/v4.36.0/$lean_name.tar.zst"
  [ "$(sum "$dest/lean.tar.zst")" = "$lean_sha" ] || { echo "lean sha256 mismatch" >&2; exit 1; }
  tar --zstd -xf "$dest/lean.tar.zst" -C "$dest"
  rm -f "$dest/lean.tar.zst"
  echo "LEAN=$dest/$lean_name/bin/lean"
fi
if [ -n "$tla" ]; then
  # v1.8.0 is a pre-release that upstream republishes in place. This is the jar of 2026-11-26, which
  # the release tla2tools-1.8.0-67f9575c of this repository keeps.
  tla_sha=67f9575c3b9ef7a0787b1bded34812862ffe79d711298e5a75b1a77720b19928
  curl -fsSL --retry 3 --retry-all-errors -o "$dest/tla2tools.jar" https://github.com/wevm/zeptos/releases/download/tla2tools-1.8.0-67f9575c/tla2tools.jar
  [ "$(sum "$dest/tla2tools.jar")" = "$tla_sha" ] || { echo "tla2tools sha256 mismatch" >&2; exit 1; }
  echo "TLA2TOOLS_JAR=$dest/tla2tools.jar"
fi
