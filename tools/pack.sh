#!/bin/sh
# tools/pack.sh TAG IN OUT - pack a release's C libraries as the archives that tools/zigpins.zig pins.
#
# IN holds `libzeptos-TARGET.a` files of tools/library.sh and `zembedcore-TARGET-IMAGE.a` files of
# tools/zembed.sh. Each becomes OUT/NAME-TAG-REST.tar.gz. Names, times and owners are fixed, so a library
# always gives the same archive and the same hash. The file is at the top of the archive: Zig 0.17.1's
# `zig fetch` caches an archive with a root directory under a hash that a later build refuses.
set -eu
[ $# -eq 3 ] || { sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 1; }
tag=$1 in=$2 out=$3
mkdir -p "$out"
work=$(mktemp -d "${TMPDIR:-/tmp}/zeptos-pack.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
for file in "$in"/libzeptos-*.a "$in"/zembedcore-*.a; do
  [ -f "$file" ] || continue
  name=${file##*/}
  kind=${name%%-*}
  rest=${name#*-}
  # build.zig links `libzeptos.a`, and Zembed's build.zig finds each library by its target and image.
  inside=$name
  [ "$kind" != libzeptos ] || inside=libzeptos.a
  cp "$file" "$work/$inside"
  tar --mtime=@0 --owner=0 --group=0 --numeric-owner --mode=644 -cf - -C "$work" "$inside" |
    gzip -n >"$out/$kind-$tag-${rest%.a}.tar.gz"
  rm "$work/$inside"
done
