#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
version=$(cat VERSION)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
name="iPhone Photos Backup"
app="$work/$name.app"
icons="$work/AppIcon.iconset"
mkdir -p "$icons" "$app/Contents/MacOS" "$app/Contents/Resources" dist
sed "s/@VERSION@/$version/g" Assets/Info.plist > "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
for n in 16 32 128 256 512; do
  sips -z "$n" "$n" Assets/Icon.png --out "$icons/icon_${n}x${n}.png" >/dev/null
  sips -z "$((2*n))" "$((2*n))" Assets/Icon.png --out "$icons/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/AppIcon.icns"
swiftc -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 -O Sources/*.swift -o "$app/Contents/MacOS/iPhonePhotosBackup"
codesign -s - --force "$app"
codesign --verify --strict --deep "$app"
rm -rf "dist/$name.app"
ditto "$app" "dist/$name.app"
if [ "${1:-}" = "--dmg" ]; then
  mkdir "$work/disk"
  mv "$app" "$work/disk/"
  ln -s /Applications "$work/disk/Applications"
  dmg=iPhone-Photos-Backup-arm64.dmg
  hdiutil create -ov -format UDZO -fs HFS+ -volname "$name" -srcfolder "$work/disk" "dist/$dmg"
  hdiutil verify "dist/$dmg"
  (cd dist && shasum -a 256 "$dmg" > "$dmg.sha256")
fi
