#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
prefix=${AFC_PREFIX:-$(brew --prefix libimobiledevice)}
plist=${PLIST_PREFIX:-$(brew --prefix libplist)}
compile() {
  swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 \
    -I "$prefix/include" -I "$plist/include" -L "$prefix/lib" -limobiledevice-1.0 \
    -import-objc-header Scripts/AFC/Bridge.h Scripts/AFC/Reader.swift "$@"
}
if [[ ${1:-} != --app ]]; then
  compile Sources/{Backup,CaptureDay,Media,Resume,SpeedCheck,Transfer,TransferMeter}.swift \
    Scripts/AFC/Trial.swift -o .build/afc-trial
  exit
fi
app=".build/iPhone Photos Backup AFC.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
sed -e "s/@VERSION@/$(cat VERSION)/g" -e 's/iPhone Photos Backup/iPhone Photos Backup AFC/g' \
    -e 's/iphone-photo-backup</iphone-photo-backup.afc</' -e 's/iPhonePhotosBackup</AFCBackup</' \
    Assets/Info.plist > "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
icon="dist/iPhone Photos Backup.app/Contents/Resources/AppIcon.icns"
if [[ -f "$icon" ]]; then cp "$icon" "$app/Contents/Resources/"; fi
compile Sources/{Backup,CaptureDay,Devices,Guidance,Interface,Media,Model,ReleaseCheck,Resume,SpeedCheck,Transfer,TransferMeter}.swift \
  Scripts/AFC/AFCApp.swift -o "$app/Contents/MacOS/AFCBackup"
codesign -s - --force "$app"
codesign --verify --strict --deep "$app"
