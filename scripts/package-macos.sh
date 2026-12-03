#!/usr/bin/env bash
set -euo pipefail

arch="${1:-$(uname -m)}"
case "$arch" in
  arm64|x86_64) ;;
  *) echo "Unsupported macOS architecture: $arch" >&2; exit 1 ;;
esac

cd "$(dirname "$0")/.."
swift build -c release --arch "$arch" --product agy-switcher
bin_dir="$(swift build -c release --arch "$arch" --show-bin-path)"
package="agy-switcher-macos-$arch"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/$package" dist
install -m 755 "$bin_dir/agy-switcher" "$stage/$package/agy-switcher"
lipo -verify_arch "$arch" "$stage/$package/agy-switcher"
codesign --force --sign - "$stage/$package/agy-switcher"
"$stage/$package/agy-switcher" --help
cp README.md LICENSE THIRD-PARTY-NOTICES "$stage/$package/"
tar -czf "dist/$package.tar.gz" -C "$stage" "$package"
cd dist
shasum -a 256 "$package.tar.gz" > "$package.tar.gz.sha256"
