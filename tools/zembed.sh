#!/bin/sh
# tools/zembed.sh TARGET... - build Zembed's C libraries from the commit that build.zig.zon pins, and print
# the directory that `zig build -Dzembed-libraries=` takes.
#
# The pinned commit has no release, whose archive `zig build` would fetch in this script's place. TARGET is
# one of Zembed's tools/release.sh, such as x86_64-unknown-linux-gnu or aarch64-apple-darwin. Each comes with
# the images esnext, which `zeptos` links, and web, which the Zig SDK links. A library that is there already
# stays. It needs the tools of Zembed's tools/host.sh: the compiler of tools/toolchain.sh, zig, python3 and
# LLVM 22.
set -eu
[ $# -ge 1 ] || { sed -n '2,10s/^# \{0,1\}//p' "$0" >&2; exit 1; }
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
commit=$(sed -n 's|.*wevm/zembed/archive/\([0-9a-f]\{40\}\)\.tar\.gz.*|\1|p' "$root/build.zig.zon")
[ -n "$commit" ] || { echo "zembed: build.zig.zon pins no commit" >&2; exit 1; }
home=${XDG_CACHE_HOME:-$HOME/.cache}/zeptos/zembed-$commit
mkdir -p "$home/libraries"

for target; do
  for image in esnext web; do
    library=$home/libraries/zembedcore-$target-$image.a
    [ ! -f "$library" ] || continue
    if [ ! -d "$home/source" ]; then
      rm -rf "$home/clone"
      git init -q "$home/clone"
      git -C "$home/clone" fetch -q --depth 1 https://github.com/wevm/zembed "$commit" >&2
      git -C "$home/clone" checkout -q FETCH_HEAD >&2
      mv "$home/clone" "$home/source"
    fi
    built=$("$home/source/tools/host.sh" lib "$target" "$image")
    cp "$built" "$library.partial"
    mv "$library.partial" "$library"
  done
done
echo "$home/libraries"
