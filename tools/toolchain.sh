#!/bin/sh
# tools/toolchain.sh [DIST] - install the Blood compiler Zeptos pins, as Zembed does: the wevm/blood fork.
#
# The fork releases an archive of each commit for Linux and Apple silicon, which the script downloads
# and checks against `sums`. DIST is a folder with an archive and SHA256SUMS.txt built from the pinned
# commit, for a machine without a release: the fork's tools/build-wevm-toolchain.sh writes one in
# about 17 minutes on 4 cores, and needs clang and lld 22 ($BLOOD_CC).
set -eu
commit=d07ba561442fd05dc5cac5eb7bd1a89783ee59c8
version=0.0.29
sums="b0415d59dcadfe4488d68eb295eefd867b5b05ac1ee050da9d1ba9a9603ef3db  blood-0.0.29-linux-arm64.tar.gz
fa979f83f28d4da468cb31ad51c20a289cfc0f11b1c7663b10b221a0094c560b  blood-0.0.29-linux-x86_64.tar.gz
fc48266eb5d7b7cfbb4d0ed972c4ebf0f250126dbddc165aab1185ae4cb6419b  blood-0.0.29-macos-arm64.tar.gz"
home=$HOME/.blood/toolchains/v$version
stamp=$home/zeptos-commit

if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$commit" ]; then exit 0; fi

work=$(mktemp -d "${TMPDIR:-/tmp}/zeptos-blood.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }

dist=${1:-}
if [ -z "$dist" ]; then
    dist=$work/dist
    case $(uname -sm) in
    "Linux x86_64") name=linux-x86_64 ;;
    "Linux aarch64") name=linux-arm64 ;;
    "Darwin arm64") name=macos-arm64 ;;
    *) echo "toolchain: the fork releases no compiler for $(uname -sm)" >&2; exit 1 ;;
    esac
    archive=blood-$version-$name.tar.gz
    mkdir "$dist"
    fetch "https://github.com/wevm/blood/releases/download/dev-wevm-$(echo "$commit" | cut -c1-12)/$archive" "$dist/$archive"
    echo "$sums" | grep " $archive\$" >"$dist/SHA256SUMS.txt"
fi
set -- "$dist"/blood-"$version"-*.tar.gz
[ $# -eq 1 ] && [ -f "$1" ] || { echo "toolchain: no single archive in $dist" >&2; exit 1; }

# install.sh checks the archive against the sums before it unpacks it.
fetch "https://raw.githubusercontent.com/wevm/blood/$commit/tools/install/install.sh" "$work/install.sh"
rm -rf "$home"
sh "$work/install.sh" --version "$version" --repo wevm/blood \
    --archive "$1" --checksums "$dist/SHA256SUMS.txt"
case "$("$HOME/.blood/bin/blood" --version)" in
    *"wevm/blood "*) echo "$commit" >"$stamp" ;;
    *) echo "toolchain: the installed compiler is not the fork" >&2; exit 1 ;;
esac
