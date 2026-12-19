#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
swiftc -swift-version 5 -target arm64-apple-macosx14.0 -parse-as-library Sources/{ApplicationsShortcut,Backup,CaptureDay,Devices,Guidance,Media,Model,ReleaseCheck,Resume,SpeedCheck,Transfer,TransferMeter}.swift Tests/BackupTests.swift -o .build/tests
.build/tests
