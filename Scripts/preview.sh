#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -parse-as-library -swift-version 5 Sources/{Backup,Devices,Interface,Media,Model,Transfer}.swift Scripts/Preview.swift -o .build/preview
.build/preview
