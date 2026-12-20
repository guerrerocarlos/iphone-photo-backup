#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
source Scripts/AFC/compiler.sh
swiftc "${afc_flags[@]}" -D AFC_DEVELOPMENT -swift-version 5 -target arm64-apple-macosx14.0 -parse-as-library Sources/{ApplicationsShortcut,Backup,CaptureDay,Devices,Guidance,Media,Model,ReleaseCheck,Resume,SpeedCheck,Transfer,TransferMeter}.swift Tests/BackupTests.swift -o .build/tests
mkdir -p .build/mock/lib
clang -dynamiclib -arch arm64 -I "$prefix/include" -I "$plist/include" Tests/MockAFC.c -o .build/mock/lib/libimobiledevice-1.0.dylib
AFC_PREFIX="$PWD/.build/mock" .build/tests
