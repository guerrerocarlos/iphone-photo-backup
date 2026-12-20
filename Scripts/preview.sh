#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
source Scripts/AFC/compiler.sh
swiftc "${afc_flags[@]}" -D AFC_DEVELOPMENT -parse-as-library -swift-version 5 Sources/{Backup,CaptureDay,Devices,Guidance,Interface,Media,Model,ReleaseCheck,Resume,SpeedCheck,Transfer,TransferMeter}.swift Scripts/Preview.swift -o .build/preview
.build/preview
