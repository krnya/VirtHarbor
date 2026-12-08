#!/bin/bash
set -euo pipefail

if [[ $# != 3 || ( $2 != arm64 && $2 != x86_64 ) ]]; then
  echo "Usage: $0 /path/to/VirtHarbor.app {arm64|x86_64} /path/to/output.dmg" >&2
  exit 2
fi

app=$1
arch=$2
dmg=$3
root=$(cd "$(dirname "$0")/.." && pwd)
frameworks="$app/Contents/Frameworks"

for binary in "$app/Contents/MacOS/VirtHarbor" \
  "$frameworks/RoyalVNCKit.framework/RoyalVNCKit" "$frameworks"/*.dylib; do
  actual_arch=$(xcrun lipo -archs "$binary")
  if [[ $actual_arch != "$arch" ]]; then
    echo "Expected $arch for $binary, found $actual_arch" >&2
    exit 1
  fi
done

test -f "$frameworks/libHarborSpice.dylib"
test -f "$app/Contents/Resources/host.py"
codesign --verify --deep --strict "$app"

staging=$(mktemp -d "${TMPDIR:-/tmp}/virtharbor-dmg.XXXXXX")
trap 'rm -rf "$staging"' EXIT
ditto "$app" "$staging/VirtHarbor.app"
ln -s /Applications "$staging/Applications"
mkdir "$staging/Licenses"
cp "$root/LICENSE" "$staging/Licenses/VirtHarbor.txt"
cp "$root/VirtHarbor/Console/ThirdPartyNotices.txt" "$staging/Licenses/ThirdPartyNotices.txt"
cp "$root/ThirdParty/Devicon-LICENSE" "$staging/Licenses/Devicon.txt"

mkdir -p "$(dirname "$dmg")"
hdiutil create -ov -format UDZO -fs HFS+ -volname "VirtHarbor ($arch)" -srcfolder "$staging" "$dmg"
hdiutil verify "$dmg"
