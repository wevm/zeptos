#!/bin/sh
# tools/zembed.sh OUT TARGET... - build Zembed's C libraries from the commit that build.zig.zon pins, and link
# them into the directory OUT, which `zig build -Dzembed-libraries=` takes.
#
# The pinned commit has no release, whose archive `zig build` would fetch in this script's place. TARGET is
# one of Zembed's tools/release.sh, such as x86_64-unknown-linux-gnu or aarch64-apple-darwin. Each comes with
# the images esnext, which `zeptos` links, and web, which the Zig SDK links. A library that is there already
# stays. It needs the tools of Zembed's tools/host.sh: the compiler of tools/toolchain.sh, zig, python3 and
# LLVM 22.
set -eu
[ $# -ge 2 ] || { sed -n '2,10s/^# \{0,1\}//p' "$0" >&2; exit 1; }
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
commit=$(sed -n 's|.*wevm/zembed/archive/\([0-9a-f]\{40\}\)\.tar\.gz.*|\1|p' "$root/build.zig.zon")
[ -n "$commit" ] || { echo "zembed: build.zig.zon pins no commit" >&2; exit 1; }
home=${XDG_CACHE_HOME:-$HOME/.cache}/zeptos/zembed-$commit
out=$1
shift
mkdir -p "$home/libraries" "$out"
missing=
for target; do
  [ -f "$home/libraries/zembedcore-$target-esnext.a" ] && [ -f "$home/libraries/zembedcore-$target-web.a" ] || missing=1
done
# One call at a time builds a library, and one that finds its libraries does not wait.
if [ -n "$missing" ] && [ -z "${ZEPTOS_ZEMBED:-}" ]; then
  export ZEPTOS_ZEMBED=1
  if command -v flock >/dev/null; then exec flock "$home/lock" "$0" "$out" "$@"; fi
  exec lockf -k "$home/lock" "$0" "$out" "$@"
fi

for target; do
  for image in esnext web; do
    library=$home/libraries/zembedcore-$target-$image.a
    if [ ! -f "$library" ] && [ ! -d "$home/source" ]; then
      rm -rf "$home/clone"
      git init -q "$home/clone"
      git -C "$home/clone" fetch -q --depth 1 https://github.com/wevm/zembed "$commit" >&2
      git -C "$home/clone" checkout -q FETCH_HEAD >&2
      mv "$home/clone" "$home/source"
    fi
    if [ ! -f "$library" ]; then
      built=$("$home/source/tools/host.sh" lib "$target" "$image")
      cp "$built" "$library.partial"
      mv "$library.partial" "$library"
    fi
    ln -f "$library" "$out/" 2>/dev/null || cp "$library" "$out/"
  done
done
