#!/bin/sh
# Bootstrap for CI (AGENTS.md: a shell script only before a Zig binary exists). Installs the
# pinned Zig, tla2tools.jar, Binaryen's wasm-opt, and, with --lean, Lean 4, each checked by sha256,
# into $1 and prints their paths for $GITHUB_ENV. No logic beyond download and verify.
# Usage: install.sh DIR [--lean]
set -eu
dest=$1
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
# v1.8.0 is a pre-release that upstream republishes in place. This is the jar of 2026-11-26, which
# the release tla2tools-1.8.0-67f9575c of this repository keeps.
tla_sha=67f9575c3b9ef7a0787b1bded34812862ffe79d711298e5a75b1a77720b19928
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
# Binaryen comes before the jar, so a jar refused by its sha256 leaves Zig and wasm-opt in place.
curl -fsSL --retry 3 --retry-all-errors -o "$dest/binaryen.tar.gz" "https://github.com/WebAssembly/binaryen/releases/download/version_133/$binaryen_name.tar.gz"
[ "$(sum "$dest/binaryen.tar.gz")" = "$binaryen_sha" ] || { echo "binaryen sha256 mismatch" >&2; exit 1; }
tar -xzf "$dest/binaryen.tar.gz" -C "$dest"
curl -fsSL --retry 3 --retry-all-errors -o "$dest/tla2tools.jar" https://github.com/wevm/zeptos/releases/download/tla2tools-1.8.0-67f9575c/tla2tools.jar
[ "$(sum "$dest/tla2tools.jar")" = "$tla_sha" ] || { echo "tla2tools sha256 mismatch" >&2; exit 1; }
if [ "${2:-}" = "--lean" ]; then
  [ -n "$lean_name" ] || { echo "no pinned Lean for $(uname -s)-$(uname -m)" >&2; exit 1; }
  curl -fsSL --retry 3 --retry-all-errors -o "$dest/lean.tar.zst" "https://github.com/leanprover/lean4/releases/download/v4.36.0/$lean_name.tar.zst"
  [ "$(sum "$dest/lean.tar.zst")" = "$lean_sha" ] || { echo "lean sha256 mismatch" >&2; exit 1; }
  tar --zstd -xf "$dest/lean.tar.zst" -C "$dest"
  rm -f "$dest/lean.tar.zst"
  echo "LEAN=$dest/$lean_name/bin/lean"
fi
echo "ZIG=$dest/$zig_name/zig"
echo "TLA2TOOLS_JAR=$dest/tla2tools.jar"
echo "WASM_OPT=$dest/binaryen-version_133/bin/wasm-opt"
