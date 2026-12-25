#!/bin/sh
# Installs zeptos from a zeptos release: picks the asset for this machine, checks it against the
# release's SHA256SUMS, and copies it to $ZEPTOS_INSTALL_DIR (default ~/.local/bin).
#
#   curl -fsSL https://raw.githubusercontent.com/wevm/zeptos/main/tools/install.sh | sh
#
# ZEPTOS_VERSION names a release tag (default: the latest release). ZEPTOS_RELEASE_URL replaces the
# whole download base, such as http://127.0.0.1:8000 for assets from `zig build release`. Each
# ZEPTOS_ variable falls back to its ZC_ name from before the rename. An earlier `zc` in the
# install directory becomes a link to `zeptos`, so scripts that run `zc` keep working.
# A bootstrap before any zeptos exists, so it is shell, as AGENTS.md allows.
set -eu

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  *) echo "zeptos install: no release for $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  arm64 | aarch64) arch=aarch64 ;;
  *) echo "zeptos install: no release for $(uname -m)" >&2; exit 1 ;;
esac
asset="zeptos-$arch-$os"

release_url=${ZEPTOS_RELEASE_URL:-${ZC_RELEASE_URL:-}}
version=${ZEPTOS_VERSION:-${ZC_VERSION:-}}
if [ -n "$release_url" ]; then
  base=$release_url
elif [ -n "$version" ]; then
  base="https://github.com/wevm/zeptos/releases/download/$version"
else
  base="https://github.com/wevm/zeptos/releases/latest/download"
fi
dir=${ZEPTOS_INSTALL_DIR:-${ZC_INSTALL_DIR:-$HOME/.local/bin}}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "$base/$asset" -o "$tmp/$asset"
curl -fsSL "$base/SHA256SUMS" -o "$tmp/SHA256SUMS"

# The asset installs only when its line in SHA256SUMS matches.
grep "  $asset\$" "$tmp/SHA256SUMS" > "$tmp/expected" || { echo "zeptos install: $asset is not in SHA256SUMS" >&2; exit 1; }
if command -v sha256sum > /dev/null; then
  (cd "$tmp" && sha256sum -c expected > /dev/null)
else
  (cd "$tmp" && shasum -a 256 -c expected > /dev/null)
fi || { echo "zeptos install: $asset does not match SHA256SUMS" >&2; exit 1; }

mkdir -p "$dir"
chmod 755 "$tmp/$asset"
mv "$tmp/$asset" "$dir/zeptos"
echo "installed $("$dir/zeptos" --version) to $dir/zeptos"
if [ -f "$dir/zc" ] || [ -L "$dir/zc" ]; then
  ln -sf zeptos "$dir/zc"
  echo "linked $dir/zc to zeptos, the command's new name"
fi
