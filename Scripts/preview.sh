#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -parse-as-library -swift-version 5 Sources/{Backup,CaptureDay,Devices,Guidance,Interface,Media,Model,ReleaseCheck,Resume,SpeedCheck,Transfer,TransferMeter}.swift Scripts/Preview.swift -o .build/preview
.build/preview
